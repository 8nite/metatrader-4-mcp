import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";

const repoRoot = path.dirname(new URL(import.meta.url).pathname);

async function testMcpServer() {
  const ws = fs.mkdtempSync(path.join(os.tmpdir(), "mt4-mcp-e2e-"));
  const outsideTxt = path.join(ws, "not-allowed.txt");
  const outsideMq4 = path.join(ws, "outside.mq4");
  fs.writeFileSync(outsideTxt, "outside");
  fs.writeFileSync(outsideMq4, "// outside");
  fs.mkdirSync(path.join(ws, "ea-strategies", "active"), { recursive: true });
  fs.writeFileSync(path.join(ws, "ea-strategies", "active", "LegitEA.mq4"), "// legit");
  fs.symlinkSync(outsideTxt, path.join(ws, "ea-strategies", "active", "link_out.mq4"));
  fs.symlinkSync(path.join(ws, "pwned.mq4"), path.join(ws, "ea-strategies", "active", "write_link.mq4"));

  const child = spawn("node", [path.join(repoRoot, "dist", "index.js")], {
    cwd: ws,
    env: { ...process.env, MT4_HOST: "127.0.0.1", MT4_PORT: "1" },
    stdio: ["pipe", "pipe", "pipe"],
  });

  let buf = "";
  const pending = new Map();
  child.stdout.on("data", (d) => {
    buf += d.toString();
    let idx;
    while ((idx = buf.indexOf("\n")) !== -1) {
      const line = buf.slice(0, idx).trim();
      buf = buf.slice(idx + 1);
      if (!line) continue;
      const msg = JSON.parse(line);
      if (msg.id && pending.has(msg.id)) {
        pending.get(msg.id)(msg);
        pending.delete(msg.id);
      }
    }
  });

  let nextId = 1;
  const call = (method, params) =>
    new Promise((resolve, reject) => {
      const id = nextId++;
      pending.set(id, resolve);
      child.stdin.write(JSON.stringify({ jsonrpc: "2.0", id, method, params }) + "\n");
      setTimeout(() => {
        if (pending.has(id)) reject(new Error(`timeout ${method}`));
      }, 5000);
    });

  const callTool = async (name, args) => {
    const res = await call("tools/call", { name, arguments: args });
    return res.result.content[0].text;
  };

  try {
    await call("initialize", {
      protocolVersion: "2024-11-05",
      capabilities: {},
      clientInfo: { name: "test", version: "1.0" },
    });

    for (const bad of ["../../mt4-mcp-poc", "..\\..\\bad", "/tmp/bad", "C:\\bad", "CON", "NUL.txt", ".hidden", "a..b", "a\0b"]) {
      const txt = await callTool("sync_ea", { ea_name: bad, ea_content: "// poc" });
      assert.match(txt, /Invalid ea_name/, `sync_ea should reject ${JSON.stringify(bad)}, got: ${txt}`);
    }
    assert.equal(fs.existsSync(path.join(ws, "mt4-mcp-poc.mq4")), false);
    assert.equal(fs.existsSync(path.join(ws, "mt4-mcp-poc_sync.log")), false);

    const symWrite = await callTool("sync_ea", { ea_name: "write_link", ea_content: "// poc" });
    assert.match(symWrite, /symbolic link/, symWrite);
    assert.equal(fs.existsSync(path.join(ws, "pwned.mq4")), false);

    const okSync = await callTool("sync_ea", { ea_name: "SafeEA_1", ea_content: "// ok" });
    assert.equal(fs.existsSync(path.join(ws, "ea-strategies", "active", "SafeEA_1.mq4")), true, okSync);

    for (const bad of ["../../mt4-mcp-poc", "CON", "foo/bar"]) {
      const txt = await callTool("compile_ea", { ea_name: bad });
      assert.match(txt, /Invalid ea_name/, `compile_ea should reject ${bad}, got: ${txt}`);
    }

    const badList = await callTool("list_local_eas", { folder: "../../other" });
    assert.match(badList, /Invalid folder/, badList);

    const badExt = await callTool("sync_ea_from_file", { file_path: outsideTxt, ea_name: "../../copied-txt" });
    assert.match(badExt, /Only \.mq4 files/, badExt);
    assert.equal(fs.existsSync(path.join(ws, "copied-txt.mq4")), false);

    const outRead = await callTool("sync_ea_from_file", { file_path: outsideMq4, ea_name: "Copied" });
    assert.match(outRead, /Access denied/, outRead);

    const symRead = await callTool("sync_ea_from_file", { file_path: "ea-strategies/active/link_out.mq4", ea_name: "Copied" });
    assert.match(symRead, /Access denied/, symRead);

    const validRead = await callTool("sync_ea_from_file", { file_path: "ea-strategies/active/LegitEA.mq4", ea_name: "LegitCopy" });
    assert.equal(fs.existsSync(path.join(ws, "ea-strategies", "active", "LegitCopy.mq4")), true, validRead);

    console.log("MCP E2E TESTS PASSED");
  } finally {
    child.kill();
    fs.rmSync(ws, { recursive: true, force: true });
  }
}

async function testBridgeServer() {
  const mt4 = fs.mkdtempSync(path.join(os.tmpdir(), "mt4-bridge-e2e-"));
  const hash = "A".repeat(32);
  const experts = path.join(mt4, hash, "MQL4", "Experts");
  const files = path.join(mt4, hash, "MQL4", "Files");
  fs.mkdirSync(experts, { recursive: true });
  fs.mkdirSync(files, { recursive: true });
  fs.writeFileSync(path.join(files, "market_data_EURUSD.txt"), "bid=1.1\n");
  fs.writeFileSync(path.join(files, "history_7d.txt"), "ticket=1\n");
  fs.symlinkSync(path.join(mt4, "pwned.mq4"), path.join(experts, "sym_ea.mq4"));

  const port = 18089;
  const child = spawn("node", [path.join(repoRoot, "windows-server", "server.js")], {
    env: { ...process.env, PORT: String(port), MT4_DATA_PATH: mt4 },
    stdio: ["ignore", "pipe", "pipe"],
  });

  await new Promise((res, rej) => {
    const t = setTimeout(() => rej(new Error("bridge startup timeout")), 5000);
    child.stdout.on("data", (d) => {
      if (d.toString().includes("running")) {
        clearTimeout(t);
        res();
      }
    });
  });

  const base = `http://127.0.0.1:${port}`;
  try {
    for (const bad of ["../../pwned", "..\\..\\pwned", "/tmp/pwned", "CON", "nul.mq4", ".hidden", "a..b"]) {
      const r = await fetch(`${base}/api/ea/upload`, {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ ea_name: bad, ea_content: "// poc" }),
      });
      assert.equal(r.status, 400, `upload ${bad} expected 400 got ${r.status}`);
    }
    assert.equal(fs.existsSync(path.join(mt4, "pwned.mq4")), false);

    const sr = await fetch(`${base}/api/ea/upload`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ ea_name: "sym_ea", ea_content: "// poc" }),
    });
    assert.equal(sr.status, 400);
    assert.equal(fs.existsSync(path.join(mt4, "pwned.mq4")), false);

    const nsr = await fetch(`${base}/api/ea/upload`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ ea_name: "GoodEA", ea_content: { bad: true } }),
    });
    assert.equal(nsr.status, 400);

    const okr = await fetch(`${base}/api/ea/upload`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ ea_name: "Good_EA-1", ea_content: "// ok" }),
    });
    assert.equal(okr.status, 200);
    assert.equal(fs.existsSync(path.join(experts, "Good_EA-1.mq4")), true);

    const cr = await fetch(`${base}/api/ea/compile`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ ea_name: "../../bad" }),
    });
    assert.equal(cr.status, 400);

    const mr = await fetch(`${base}/api/market/..%2F..%2Fother`);
    assert.equal(mr.status, 400);

    assert.equal((await fetch(`${base}/api/history?days=../../other`)).status, 400);
    assert.equal((await fetch(`${base}/api/history?days=7&days=../../other`)).status, 400);
    assert.equal((await fetch(`${base}/api/history?days=0`)).status, 400);
    assert.equal((await fetch(`${base}/api/history?days=7`)).status, 200);
    assert.equal((await fetch(`${base}/api/market/EURUSD`)).status, 200);

    console.log("BRIDGE E2E TESTS PASSED");
  } finally {
    child.kill();
    fs.rmSync(mt4, { recursive: true, force: true });
  }
}

await testMcpServer();
await testBridgeServer();
