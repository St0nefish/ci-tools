// Offline stand-in for the model API and an HTTPS proxy, for tests/claude-review/probe-surface.sh.
// Never contacts anything. Env: OUT (directory for the logs), SCENARIO (JSON file: the tool calls
// the "model" makes on its first turn; "@HOME@" in a string is replaced with the scratch HOME the
// shim recorded in $OUT/home-path).
//   API   on 127.0.0.1, port written to $OUT/api-port. Every request body is saved as
//         $OUT/req-<n>.json ({n, kind, url, body}). The main session (its tools include
//         StructuredOutput) gets the scenario's tool calls first, then a StructuredOutput call;
//         any other session (a child agent) gets a short text answer.
//   proxy on 127.0.0.1, port written to $OUT/proxy-port: logs every CONNECT or request to
//         $OUT/proxy.log and refuses it, so any traffic besides the model API is visible.
const http = require("http");
const fs = require("fs");
const out = process.env.OUT;
const scenario = fs.readFileSync(process.env.SCENARIO, "utf8");
let n = 0;

function sse(res, model, blocks, stop) {
  res.writeHead(200, { "content-type": "text/event-stream", "request-id": "req_probe" });
  const ev = (t, d) => res.write(`event: ${t}\ndata: ${JSON.stringify(Object.assign({ type: t }, d))}\n\n`);
  ev("message_start", {
    message: {
      id: "msg_probe" + n, type: "message", role: "assistant", model, content: [],
      stop_reason: null, stop_sequence: null, usage: { input_tokens: 10, output_tokens: 1 },
    },
  });
  blocks.forEach((b, i) => {
    if (b.type === "text") {
      ev("content_block_start", { index: i, content_block: { type: "text", text: "" } });
      ev("content_block_delta", { index: i, delta: { type: "text_delta", text: b.text } });
    } else {
      ev("content_block_start", { index: i, content_block: { type: "tool_use", id: b.id, name: b.name, input: {} } });
      ev("content_block_delta", { index: i, delta: { type: "input_json_delta", partial_json: JSON.stringify(b.input) } });
    }
    ev("content_block_stop", { index: i });
  });
  ev("message_delta", { delta: { stop_reason: stop, stop_sequence: null }, usage: { output_tokens: 10 } });
  ev("message_stop", {});
  res.end();
}

const api = http.createServer((req, res) => {
  let body = "";
  req.on("data", (c) => (body += c));
  req.on("end", () => {
    n += 1;
    let j = {};
    try { j = JSON.parse(body); } catch (e) { /* not JSON */ }
    const msgs = JSON.stringify(j.messages || []);
    const main = (j.tools || []).some((t) => t.name === "StructuredOutput");
    let kind = "other";
    if (j.messages && main) {
      if (msgs.includes("toolu_probe_final")) kind = "main-done";
      else if (msgs.includes("tool_result")) kind = "main-final";
      else kind = "main-first";
    } else if (j.messages) kind = "child";
    fs.writeFileSync(`${out}/req-${n}.json`, JSON.stringify({ n, kind, url: req.url, body }));
    const model = j.model || "unknown";
    if (kind === "other") {
      res.writeHead(200, { "content-type": "application/json" });
      return res.end("{}");
    }
    if (kind === "main-first") {
      let home = "/nonexistent";
      try { home = fs.readFileSync(`${out}/home-path`, "utf8").trim(); } catch (e) { /* none */ }
      return sse(res, model, JSON.parse(scenario.split("@HOME@").join(home)), "tool_use");
    }
    if (kind === "main-final") {
      return sse(res, model, [{
        type: "tool_use", id: "toolu_probe_final", name: "StructuredOutput",
        input: {
          verdict: "comment", coverage: "full", summary: "probe",
          security: { status: "clear", notes: "" }, quality_notes: "", gaps: [], findings: [],
        },
      }], "tool_use");
    }
    if (kind === "main-done") return sse(res, model, [{ type: "text", text: "done" }], "end_turn");
    return sse(res, model, [{ type: "text", text: "CHILD DONE: no findings" }], "end_turn");
  });
});

const proxy = http.createServer((req, res) => {
  fs.appendFileSync(`${out}/proxy.log`, `HTTP ${req.method} ${req.url}\n`);
  res.writeHead(502);
  res.end();
});
proxy.on("connect", (req, sock) => {
  fs.appendFileSync(`${out}/proxy.log`, `CONNECT ${req.url}\n`);
  sock.end("HTTP/1.1 502 Bad Gateway\r\n\r\n");
});

api.listen(0, "127.0.0.1", () => {
  proxy.listen(0, "127.0.0.1", () => {
    fs.writeFileSync(`${out}/proxy-port`, String(proxy.address().port));
    fs.writeFileSync(`${out}/api-port`, String(api.address().port));
  });
});
