#!/usr/bin/env node
/**
 * rwkv-think-proxy.js — 把 RWKV7 混在正文里的思考拆到 reasoning_content
 *
 * 背景：RWKV7 G1m 的 chat template 故意写成 `'<think'`（不闭合），模型自己补一个 '>' 才开始
 * 推理，结尾用 '</think>' 收尾，偶尔在正文尾部漏一个 '✿'。llama.cpp 的解析器只认输出里的
 * '<think>'，所以整段思考都留在 content 里。
 *
 * 本代理只做一件事：转发 /v1/chat/completions，把切分规则应用上去。其它路径原样透传。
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
const KEEP = CLOSE.length - 1; // 跨块匹配时保留的尾巴长度

// 正文里要剥掉的控制标记。RWKV 在 bot 风格用 ✿ 收尾，在带工具/多轮的风格下
// 会吐 <turn_end> 和 </tool_result>，这些都不该出现在给用户看的正文里。
const CONTENT_MARKERS = ['<turn_end>', '</turn_end>', '</tool_result>', '✿'];

function stripMarkers(s) {
  if (typeof s !== 'string') return s;
  let out = s;
  for (const m of CONTENT_MARKERS) out = out.split(m).join('');
  return out;
}

// 流式切分时，如果缓冲结尾正好是某个标记的前半截，就不能发出去：
// 只保留固定长度的尾巴没用，会因为标记起始位置更靠前而漏出半截。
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

// ---------------------------------------------------------------- 切分状态机

function makeSplitter() {
  let state = 'reasoning'; // reasoning | content
  let buf = '';            // 思考缓冲
  let cbuf = '';           // 正文缓冲（为了剥掉被拆到两个 chunk 的标记）
  let sawFirst = false;

  function pushContent(s) {
    cbuf += s;
    const cut = safeEmitLength(cbuf);
    if (cut <= 0) return {};
    const out = stripMarkers(cbuf.slice(0, cut));
    cbuf = cbuf.slice(cut);
    return out ? { content: out } : {};
  }

  return {
    feed(delta) {
      if (state === 'content') return pushContent(delta);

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
      const out = stripMarkers(cbuf);
      cbuf = '';
      return out ? { content: out } : {};
    },
  };
}

// ---------------------------------------------------------------- SSE 事件改写

const splittersByChoice = new Map();

function transformEvent(eventText) {
  const lines = eventText.split('\n');
  const out = [];
  let touched = false;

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
    if (Array.isArray(obj.choices)) {
      for (const ch of obj.choices) {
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
        touched = true;
      }
    }
    out.push('data: ' + JSON.stringify(obj));
  }
  return { text: out.join('\n'), touched };
}

function flushRemainders() {
  const events = [];
  for (const [index, sp] of splittersByChoice) {
    const r = sp.flush();
    if (r) {
      const ev = { index, delta: {} };
      if (r.reasoning_content) ev.delta.reasoning_content = r.reasoning_content;
      if (r.content) ev.delta.content = stripMarkers(r.content);
      if (Object.keys(ev.delta).length) events.push('data: ' + JSON.stringify({ choices: [ev] }));
    }
  }
  splittersByChoice.clear();
  return events;
}

// ---------------------------------------------------------------- 非流式改写

function transformBody(obj) {
  if (!obj || !Array.isArray(obj.choices)) return false;
  for (const ch of obj.choices) {
    const m = ch.message;
    if (!m || typeof m.content !== 'string') continue;
    let c = m.content;
    if (c.startsWith('>')) c = c.slice(1);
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

    // RWKV 在 `### Assistant` 风格下不会自己收尾：答完会接着编造下一轮对话
    // （`### User ... ### Assistant ...`），一直编到 max_tokens。
    // 客户端没给 stop 时补一组止损串；`✿` 是 bot 风格的轮次终止符。
    let forwardBody = body;
    if (parsed && (!Array.isArray(parsed.stop) || parsed.stop.length === 0)) {
      // <turn_end> 是 RWKV 在带工具/多轮风格下的轮次终止符，llama.cpp 不会自己停
      parsed.stop = ['<turn_end>', '\n### User', '\n### Assistant', '✿'];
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

      const dec = new StringDecoder('utf8');
      let pending = '';
      let anySplit = false;

      upRes.on('data', (chunk) => {
        pending += dec.write(chunk);
        let idx;
        while ((idx = pending.indexOf('\n\n')) >= 0) {
          const evt = pending.slice(0, idx);
          pending = pending.slice(idx + 2);
          const r = transformEvent(evt);
          if (r.touched) anySplit = true;
          res.write(r.text + '\n\n');
        }
      });

      upRes.on('end', () => {
        pending += dec.end();
        if (pending.trim()) res.write(transformEvent(pending).text + '\n\n');
        for (const e of flushRemainders()) res.write(e + '\n\n');
        res.end();
        console.log(`[stream] ${res.statusCode} ${Date.now() - started}ms split=${anySplit}`);
      });

      upRes.on('error', () => { try { res.end(); } catch {} });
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
