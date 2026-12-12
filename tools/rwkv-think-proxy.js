#!/usr/bin/env node
/**
 * rwkv-think-proxy.js — RWKV7 的输出整形代理
 *
 * 背景：RWKV7 G1m 的 chat template 用一套纯文本协议：
 *   - 模板故意写成 `'<think'`（不闭合），模型自己补一个 '>' 才开始推理，`</think>` 收尾；
 *   - 带工具时用 `<tool_calls> [...] </tool_calls>` 表达调用，返回结果走 `User: <tool_result>…`。
 * llama.cpp 两样都不认：思考会糊在正文里，工具调用也不会变成 OpenAI 的 tool_calls。
 * 更糟的是它不认 `</tool_calls>` 这个停止点，模型会接着把假的工具结果和下一轮对话也编出来。
 *
 * 本代理做三件事：
 *   1. 切分   </think> 之前 → reasoning_content，之后 → content；剥掉 '>'、'✿'、<turn_end> 等标记
 *   2. 翻译   把完整的 <tool_calls> 块转成 OpenAI 的 delta.tool_calls / message.tool_calls
 *   3. 止损   一看到 </tool_calls> 就收尾并掐断上游，杜绝模型自编工具结果
 *
 * 用法：
 *   node tools\rwkv-think-proxy.js                       # 监听 8083 → 转发 8082
 *   node tools\rwkv-think-proxy.js --listen 8083 --upstream http://127.0.0.1:8082
 */

const http = require('http');
const { URL } = require('url');
const { StringDecoder } = require('string_decoder');

function argValue(name, def) {
  const i = process.argv.indexOf(name);
  return i >= 0 && process.argv[i + 1] ? process.argv[i + 1] : def;
}

const LISTEN_PORT = parseInt(argValue('--listen', '8083'), 10);
const UPSTREAM = new URL(argValue('--upstream', 'http://127.0.0.1:8082'));
const CLOSE = '</think>';
const KEEP = CLOSE.length - 1; // 跨块匹配 </think> 时保留的尾巴长度

const TOOL_OPEN = '<tool_calls>';
const TOOL_CLOSE = '</tool_calls>';

// 正文里要剥掉的控制标记。RWKV 在 bot 风格用 ✿ 收尾，带工具/多轮时会吐 <turn_end>、</tool_result>。
const CONTENT_MARKERS = ['<turn_end>', '</turn_end>', '</tool_result>', '✿'];

function stripMarkers(s) {
  if (typeof s !== 'string') return s;
  let out = s;
  for (const m of CONTENT_MARKERS) out = out.split(m).join('');
  return out;
}

// 缓冲结尾正好是某个标记的前半截时，不能立刻发出去，否则会漏出半截标记
function safeEmitLength(s) {
  let back = 0;
  for (const m of CONTENT_MARKERS) {
    const max = Math.min(m.length - 1, s.length);
    for (let k = max; k > 0; k--) {
      if (s.endsWith(m.slice(0, k))) { if (k > back) back = k; break; }
    }
  }
  return s.length - back;
}

function suffixPrefixLen(s, m) {
  const max = Math.min(m.length - 1, s.length);
  for (let k = max; k > 0; k--) {
    if (s.endsWith(m.slice(0, k))) return k;
  }
  return 0;
}

function isCompleteJson(s) {
  if (typeof s !== 'string' || !s.trim()) return false;
  try { JSON.parse(s); return true; } catch { return false; }
}

// ---------------------------------------------------------------- 工具调用解析

function parseToolCalls(text) {
  let s = String(text || '').trim();
  if (!s) return [];
  let v;
  try {
    v = JSON.parse(s);
  } catch {
    const m = s.match(/\[[\s\S]*\]/);
    if (!m) return [];
    try { v = JSON.parse(m[0]); } catch { return []; }
  }
  let arr;
  if (Array.isArray(v)) arr = v;
  else if (Array.isArray(v?.tool_calls)) arr = v.tool_calls;
  else if (v?.function || v?.name) arr = [v];
  else return [];

  const out = [];
  const seen = new Set();
  for (let i = 0; i < arr.length && out.length < 4; i++) {
    const c = arr[i] || {};
    const fn = c.function || c;
    const name = fn.name || c.name;
    if (!name) continue;
    let args = fn.arguments ?? c.arguments ?? {};
    if (typeof args !== 'string') args = JSON.stringify(args);
    const key = name + '\u0000' + args;
    if (seen.has(key)) continue; // 模型常把同一个调用重复写很多遍
    seen.add(key);
    out.push({
      index: out.length,
      id: c.id || ('call_' + Date.now().toString(36) + out.length),
      type: 'function',
      function: { name, arguments: args },
    });
  }
  return out;
}

// ---------------------------------------------------------------- 切分状态机

function makeSplitter() {
  let state = 'reasoning'; // reasoning | content | tool | after
  let buf = '';            // 思考缓冲
  let cbuf = '';           // 正文缓冲
  let tbuf = '';           // 工具块缓冲
  let sawFirst = false;

  const api = {
    emittedTools: 0,
    done: false,

    feed(delta) {
      if (state === 'content') return pushContent(delta);
      if (state === 'tool') return pushTool(delta);
      if (state === 'after') return {};

      buf += delta;
      if (!sawFirst && buf.length > 0) {
        // 开头的 '>' 是模型替模板补的闭合符，丢掉
        if (buf[0] === '>') buf = buf.slice(1);
        sawFirst = true;
      }

      const i = buf.indexOf(CLOSE);
      if (i >= 0) {
        const reasoning = buf.slice(0, i);
        const rest = buf.slice(i + CLOSE.length);
        state = 'content';
        buf = '';
        const r = pushContent(rest);
        if (reasoning) r.reasoning_content = reasoning;
        return r;
      }

      if (buf.length > KEEP) {
        const out = buf.slice(0, buf.length - KEEP);
        buf = buf.slice(-KEEP);
        return out ? { reasoning_content: out } : {};
      }
      return {};
    },

    /** 流结束时把残留冲出去：没等到 </think> 就当正文，避免丢内容 */
    flush() {
      if (state === 'reasoning') {
        const rest = stripMarkers(buf);
        buf = '';
        state = 'content';
        return rest ? { content: rest } : {};
      }
      if (state === 'content') {
        const out = stripMarkers(cbuf);
        cbuf = '';
        return out ? { content: out } : {};
      }
      // tool 模式没等到 </tool_calls>：块不完整，丢掉，别把半个 JSON 当正文
      return {};
    },
  };

  function pushContent(chunk) {
    cbuf += chunk;

    // 先看有没有工具块开始
    const ti = cbuf.indexOf(TOOL_OPEN);
    if (ti >= 0) {
      const pre = stripMarkers(cbuf.slice(0, ti));
      tbuf = cbuf.slice(ti + TOOL_OPEN.length);
      cbuf = '';
      state = 'tool';
      const r = {};
      if (pre) r.content = pre;
      // 同一个 chunk 里可能已经带了整段工具块
      Object.assign(r, pushTool(''));
      return r;
    }

    // 正常增量发送；尾巴要避开「可能是 TOOL_OPEN 前缀」的部分
    let cut = safeEmitLength(cbuf);
    const hold = suffixPrefixLen(cbuf, TOOL_OPEN);
    if (hold > 0) cut = Math.min(cut, cbuf.length - hold);
    if (cut <= 0) return {};

    const out = stripMarkers(cbuf.slice(0, cut));
    cbuf = cbuf.slice(cut);
    return out ? { content: out } : {};
  }

  function pushTool(chunk) {
    tbuf += chunk;
    const ci = tbuf.indexOf(TOOL_CLOSE);
    if (ci < 0) return {};

    const inner = tbuf.slice(0, ci);
    tbuf = '';
    state = 'after';
    api.done = true;

    const calls = parseToolCalls(inner);
    if (!calls.length) return {};
    api.emittedTools = calls.length;
    return { tool_calls: calls };
  }

  return api;
}

// ---------------------------------------------------------------- SSE 事件改写

const splittersByChoice = new Map();
const nativeArgBuf = new Map(); // 原生 tool_calls 的参数分片累积
let lastId = null;
let lastModel = null;

function transformEvent(eventText) {
  const lines = eventText.split('\n');
  const out = [];
  let touched = false;
  let toolDone = false;

  for (const line of lines) {
    if (!line.startsWith('data:')) {
      out.push(line);
      continue;
    }
    const payload = line.slice(5).trim();
    if (payload === '[DONE]' || payload === '') {
      out.push(line);
      continue;
    }
    let obj;
    try {
      obj = JSON.parse(payload);
    } catch {
      out.push(line);
      continue;
    }
    if (obj.id) lastId = obj.id;
    if (obj.model) lastModel = obj.model;

    if (Array.isArray(obj.choices)) {
      for (const ch of obj.choices) {
        // llama.cpp 会自己把 <tool_calls> 解析成原生 tool_calls 分片。
        // 模型不认停止点，会反复输出同一组调用直到 max_tokens，
        // 所以一旦参数拼成完整 JSON，就认为这一次调用结束了。
        if (ch.delta && Array.isArray(ch.delta.tool_calls)) {
          for (const tc of ch.delta.tool_calls) {
            const idx = tc.index ?? 0;
            const frag = tc.function && tc.function.arguments;
            if (typeof frag === 'string') {
              const acc = (nativeArgBuf.get(idx) || '') + frag;
              nativeArgBuf.set(idx, acc);
              if (isCompleteJson(acc)) toolDone = true;
            }
          }
        }
        const d = ch.delta;
        if (!d || typeof d.content !== 'string' || d.content.length === 0) continue;
        const key = ch.index || 0;
        let sp = splittersByChoice.get(key);
        if (!sp) { sp = makeSplitter(); splittersByChoice.set(key, sp); }
        const r = sp.feed(d.content);
        delete d.content;
        if (r.reasoning_content) d.reasoning_content = r.reasoning_content;
        if (r.content) {
          const c = stripMarkers(r.content);
          if (c) d.content = c;
        }
        if (r.tool_calls) {
          d.tool_calls = r.tool_calls;
          toolDone = true;
        }
        if (sp.done) toolDone = true;
        touched = true;
      }
    }
    out.push('data: ' + JSON.stringify(obj));
  }
  return { text: out.join('\n'), touched, toolDone };
}

function flushRemainders() {
  const events = [];
  for (const [index, sp] of splittersByChoice) {
    const r = sp.flush();
    if (r && (r.content || r.reasoning_content)) {
      const delta = {};
      if (r.reasoning_content) delta.reasoning_content = r.reasoning_content;
      if (r.content) delta.content = stripMarkers(r.content);
      events.push('data: ' + JSON.stringify({ choices: [{ index, delta }] }));
    }
  }
  splittersByChoice.clear();
  return events;
}

function finishChunk() {
  return 'data: ' + JSON.stringify({
    id: lastId || 'chatcmpl-rwkv',
    object: 'chat.completion.chunk',
    created: Math.floor(Date.now() / 1000),
    model: lastModel || 'rwkv',
    choices: [{ index: 0, delta: {}, finish_reason: 'tool_calls' }],
  }) + '\n\n';
}

// ---------------------------------------------------------------- 非流式改写

const TOOL_BLOCK_RE = /<tool_calls>([\s\S]*?)<\/tool_calls>/i;

function transformBody(obj) {
  if (!obj || !Array.isArray(obj.choices)) return false;
  for (const ch of obj.choices) {
    const m = ch.message;
    if (!m || typeof m.content !== 'string') continue;

    // 上游已给出原生 tool_calls：只保留参数能解析成 JSON 的、去重后最多 4 个
    if (Array.isArray(m.tool_calls) && m.tool_calls.length) {
      const valid = [];
      for (const tc of m.tool_calls) {
        const args = tc.function && tc.function.arguments;
        if (!isCompleteJson(args)) continue;
        if (valid.some((v) => v.function.name === tc.function.name && v.function.arguments === args)) continue;
        valid.push({ id: tc.id, type: tc.type || 'function', function: { name: tc.function.name, arguments: args } });
        if (valid.length >= 4) break;
      }
      if (valid.length) {
        m.tool_calls = valid;
        ch.finish_reason = 'tool_calls';
        // 模型会在调用之后自编 "User: <tool_result>…" 和下一轮回答，截掉
        let c = m.content;
        if (c.startsWith('>')) c = c.slice(1);
        const cut = c.search(/(?:^|\n)\s*(?:User:|AI:|<tool_result>)/);
        if (cut >= 0) c = c.slice(0, cut);
        const i = c.indexOf(CLOSE);
        if (i >= 0) {
          m.reasoning_content = stripMarkers(c.slice(0, i));
          m.content = stripMarkers(c.slice(i + CLOSE.length)).trim();
        } else {
          m.content = stripMarkers(c).trim();
        }
      } else {
        delete m.tool_calls;
      }
      continue;
    }

    let c = m.content;
    if (c.startsWith('>')) c = c.slice(1);

    // 先摘出工具块，避免它被当成正文
    const tm = c.match(TOOL_BLOCK_RE);
    if (tm) {
      const calls = parseToolCalls(tm[1]);
      c = c.slice(0, tm.index); // 块之后的内容是模型自己编的，直接丢掉
      if (calls.length) {
        // message.tool_calls 不带 index（index 只用于流式 delta）
        m.tool_calls = calls.map((c) => {
          const o = { id: c.id, type: c.type, function: c.function };
          return o;
        });
        ch.finish_reason = 'tool_calls';
      }
    }

    const i = c.indexOf(CLOSE);
    if (i >= 0) {
      m.reasoning_content = stripMarkers(c.slice(0, i));
      m.content = stripMarkers(c.slice(i + CLOSE.length));
    } else {
      m.content = stripMarkers(c);
    }
  }
  return true;
}

// ---------------------------------------------------------------- HTTP

function proxyPlain(req, res, body) {
  const headers = { ...req.headers };
  delete headers.host;
  delete headers['accept-encoding'];
  if (body && body.length) headers['content-length'] = Buffer.byteLength(body);

  const up = http.request({
    protocol: UPSTREAM.protocol,
    hostname: UPSTREAM.hostname,
    port: UPSTREAM.port,
    method: req.method,
    path: req.url,
    headers,
  }, (upRes) => {
    const outHeaders = { ...upRes.headers };
    delete outHeaders['content-encoding'];
    delete outHeaders['transfer-encoding'];
    res.writeHead(upRes.statusCode || 502, outHeaders);
    upRes.pipe(res);
  });

  up.on('error', (e) => {
    if (!res.headersSent) res.writeHead(502, { 'content-type': 'application/json' });
    res.end(JSON.stringify({ error: { message: 'upstream unreachable: ' + e.message } }));
  });
  res.on('close', () => up.destroy());
  if (body && body.length) up.write(body);
  up.end();
}

const server = http.createServer((req, res) => {
  const started = Date.now();

  if (req.url === '/healthz') {
    res.writeHead(200, { 'content-type': 'application/json' });
    return res.end(JSON.stringify({ ok: true, upstream: UPSTREAM.href }));
  }

  const chunks = [];
  req.on('data', (c) => chunks.push(c));
  req.on('error', () => { try { res.destroy(); } catch {} });

  req.on('end', () => {
    const body = Buffer.concat(chunks);
    const isChat = req.url.startsWith('/v1/chat/completions') && req.method === 'POST';

    if (!isChat) return proxyPlain(req, res, body);

    let parsed;
    try { parsed = JSON.parse(body.toString('utf8')); } catch { return proxyPlain(req, res, body); }
    const wantsStream = parsed && parsed.stream === true;

    // RWKV 在 `### Assistant` 风格下不会自己收尾：答完会接着编造下一轮对话，
    // 一直编到 max_tokens。客户端没给 stop 时补一组止损串。
    let forwardBody = body;
    if (parsed && (!Array.isArray(parsed.stop) || parsed.stop.length === 0)) {
      // </tool_calls>：模型写完一次调用就该停，否则会反复输出同一组调用直到 max_tokens；
      // <turn_end> / ✿ / ###：多轮与 bot 风格下的轮次终止符。
      parsed.stop = ['</tool_calls>', '\n### User', '\n### Assistant', '✿'];
      forwardBody = Buffer.from(JSON.stringify(parsed), 'utf8');
    }

    const headers = { ...req.headers };
    delete headers.host;
    delete headers['accept-encoding']; // SSE 不能被 gzip 包住
    headers['content-length'] = Buffer.byteLength(forwardBody);

    const up = http.request({
      protocol: UPSTREAM.protocol,
      hostname: UPSTREAM.hostname,
      port: UPSTREAM.port,
      method: 'POST',
      path: req.url,
      headers,
    }, (upRes) => {
      if (!wantsStream) {
        const bufs = [];
        upRes.on('data', (c) => bufs.push(c));
        upRes.on('end', () => {
          const raw = Buffer.concat(bufs).toString('utf8');
          let ok = false;
          try {
            const o = JSON.parse(raw);
            ok = transformBody(o);
            const payload = JSON.stringify(o);
            res.writeHead(upRes.statusCode || 200, {
              'content-type': 'application/json; charset=utf-8',
              'content-length': Buffer.byteLength(payload),
            });
            res.end(payload);
          } catch { /* 原样返回 */ }
          if (!ok) {
            res.writeHead(upRes.statusCode || 200, {
              'content-type': upRes.headers['content-type'] || 'application/json',
              'content-length': Buffer.byteLength(raw),
            });
            res.end(raw);
          }
          console.log(`[non-stream] ${res.statusCode} ${Date.now() - started}ms split=${ok}`);
        });
        return;
      }

      // ---- 流式
      res.writeHead(upRes.statusCode || 200, {
        'content-type': 'text/event-stream; charset=utf-8',
        'cache-control': 'no-cache',
        'connection': 'keep-alive',
        'x-accel-buffering': 'no',
      });
      splittersByChoice.clear();
      nativeArgBuf.clear();

      const dec = new StringDecoder('utf8');
      let pending = '';
      let anySplit = false;
      let finished = false;
      let toolUsed = false;

      const finishNow = () => {
        if (finished) return;
        finished = true;
        for (const e of flushRemainders()) res.write(e + '\n\n');
        if (toolUsed) {
          res.write(finishChunk());
          res.write('data: [DONE]\n\n');
          console.log(`[stream] ${res.statusCode} ${Date.now() - started}ms tools=yes split=${anySplit}`);
        }
        res.end();
        // 工具调用已经完整，上游继续生成的只会是编造的内容，直接掐断
        if (toolUsed) up.destroy();
      };

      upRes.on('data', (chunk) => {
        pending += dec.write(chunk);
        let idx;
        while ((idx = pending.indexOf('\n\n')) >= 0) {
          const evt = pending.slice(0, idx);
          pending = pending.slice(idx + 2);
          const r = transformEvent(evt);
          if (r.touched) anySplit = true;
          if (r.toolDone) toolUsed = true;
          res.write(r.text + '\n\n');
          if (toolUsed) { finishNow(); return; }
        }
      });

      upRes.on('end', () => {
        if (finished) return;
        pending += dec.end();
        if (pending.trim()) {
          const r = transformEvent(pending);
          if (r.toolDone) toolUsed = true;
          res.write(r.text + '\n\n');
        }
        finishNow();
        console.log(`[stream] ${res.statusCode} ${Date.now() - started}ms split=${anySplit}${toolUsed ? ' tools=yes' : ''}`);
      });

      upRes.on('error', () => { try { finishNow(); } catch {} });
    });

    up.on('error', (e) => {
      if (!res.headersSent) res.writeHead(502, { 'content-type': 'application/json' });
      res.end(JSON.stringify({ error: { message: 'upstream unreachable: ' + e.message } }));
    });
    res.on('close', () => up.destroy());
    up.write(forwardBody);
    up.end();
  });
});

server.listen(LISTEN_PORT, '127.0.0.1', () => {
  console.log(`rwkv-think-proxy listening on http://127.0.0.1:${LISTEN_PORT}  ->  ${UPSTREAM.href}`);
});
