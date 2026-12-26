// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: 2026 Dan Park <dpark.sports@gmail.com>

import { randomBytes } from "node:crypto";
import { createWriteStream } from "node:fs";
import { readFile } from "node:fs/promises";
import { createServer } from "node:http";
import { basename, dirname, join } from "node:path";
import { pipeline } from "node:stream/promises";
import { fileURLToPath } from "node:url";
import { UserError } from "../errors.mjs";
import { createDesktop } from "./desktop.mjs";
import { TransferFlow } from "./flow.mjs";

const WEB = join(dirname(fileURLToPath(import.meta.url)), "..", "..", "web");
const JSON_LIMIT = 1 << 20;
const IDLE_MINUTES = 60;
// How long the page may take to come back after it says goodbye. It says so whenever the browser
// unloads it, which a reload does before it comes straight back; a tab that was closed never does.
const BYE_GRACE_MS = 60_000;

/** The page asks for nothing else from anywhere, and nobody else may show it. */
const HEADERS = {
  "Cache-Control": "no-store",
  "Content-Security-Policy":
    "default-src 'none'; script-src 'self'; style-src 'self'; img-src 'self' data:; connect-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'",
  "Referrer-Policy": "no-referrer",
  "X-Content-Type-Options": "nosniff",
  "X-Frame-Options": "DENY",
};

const ASSETS = {
  "/": ["index.html", "text/html; charset=utf-8"],
  "/app.css": ["app.css", "text/css; charset=utf-8"],
  "/app.js": ["app.js", "text/javascript; charset=utf-8"],
};

/**
 * ZCode Transfer on Windows, macOS and the Linux desktops: the flow served to one
 * page in the person's own browser. Nothing is installed and nothing leaves the
 * computer: the server listens on this machine only (127.0.0.1), and answers only
 * a page that presents a token minted for this run. The token travels in the
 * address once, in the part a browser never sends to a server (after `#`), and
 * the page keeps it for its own lifetime.
 *
 * Resolves when the page can be opened, with `{ url, token, port, done, stop }`:
 * `url` is what the browser is shown (it is opened unless `open` is false), and
 * `done` settles when the server has stopped, by the page closing, by an hour
 * without a request, or by `stop()`.
 */
export async function startApp({
  desktop = createDesktop(),
  port = 0,
  open = true,
  web = WEB,
  idleMinutes = IDLE_MINUTES,
  byeGraceMs = BYE_GRACE_MS,
  workRoot,
} = {}) {
  const flow = new TransferFlow(desktop, workRoot ? { workRoot } : {});
  await TransferFlow.removeAbandonedWorkFolders();
  const token = randomBytes(24).toString("hex");

  const server = createServer((request, response) => {
    handle(request, response).catch((error) => {
      console.error(error.stack ?? error);
      if (response.headersSent) return response.end();
      response.writeHead(500, { "Content-Type": "text/plain; charset=utf-8" });
      response.end("Something went wrong.");
    });
  });
  server.listen(port, "127.0.0.1");
  await new Promise((resolve, reject) => {
    server.once("listening", resolve);
    server.once("error", reject);
  });
  const actualPort = server.address().port;
  const origin = `http://127.0.0.1:${actualPort}`;

  // The page closing, or nobody asking for a while, ends the run: the work folder must not outlive it.
  let idle = null;
  const done = new Promise((resolve) => {
    const finish = async () => {
      clearTimeout(idle);
      await flow.discard();
      server.close();
      server.closeAllConnections?.();
      resolve(0);
    };
    idle = setTimeout(finish, idleMinutes * 60_000);
    idle.unref?.();
    server.stop = finish;
  });
  server.on("close", () => clearTimeout(idle));

  /** One thing at a time: every request waits for the one before it, so steps never interleave. */
  let queue = Promise.resolve();
  // Set when the page says goodbye; the run ends when it does not come back within the grace period.
  let goodbye = null;
  const revive = () => {
    if (goodbye === null) return;
    clearTimeout(goodbye);
    goodbye = null;
  };

  async function handle(request, response) {
    clearTimeout(idle);
    idle = setTimeout(server.stop, idleMinutes * 60_000);
    idle.unref?.();
    for (const [name, value] of Object.entries(HEADERS)) response.setHeader(name, value);
    if (!request.headers.host || request.headers.host !== `127.0.0.1:${actualPort}`) return refuse(response, 403, "This page is served on this computer only.");

    const url = new URL(request.url, origin);
    const asset = ASSETS[url.pathname];
    if (request.method === "GET" && asset) {
      revive();
      response.setHeader("Content-Type", asset[1]);
      return response.end(await readFile(join(web, asset[0])));
    }
    if (!url.pathname.startsWith("/api/")) return refuse(response, 404, "Not found.");

    // The page says goodbye as it closes, through an interface that cannot carry a header.
    if (url.pathname === "/api/bye" && request.method === "POST") {
      if ((await readJson(request))?.token !== token) return refuse(response, 401, "Not this page.");
      response.end("ok");
      // A reload says goodbye too, and comes straight back: give the page time to return.
      queue.then(() => {
        goodbye = setTimeout(server.stop, byeGraceMs);
      });
      return;
    }
    // Anything a page on another site could make the browser ask for is refused: it would not
    // know the token, and its request would not come from this origin.
    if (request.headers.authorization !== `Bearer ${token}`) return refuse(response, 401, "Not this page.");
    if (request.headers.origin && request.headers.origin !== origin) return refuse(response, 403, "Not this page.");
    revive();

    const key = `${request.method} ${url.pathname}`;
    const route = ROUTES[key];
    if (!route) return refuse(response, 404, "Not found.");
    // One thing at a time; each answer shows the screens as they stand afterwards.
    const answer = await (queue = queue.then(async () => {
      const body = request.method === "POST" && url.pathname !== "/api/open" ? await readJson(request) : {};
      try {
        const extra = await route({ flow, desktop, body, url, request, response });
        if (extra?.handled) return null;
        return { ok: true, state: await flow.snapshot(), ...extra };
      } catch (error) {
        return error instanceof UserError
          ? { status: 400, body: { ok: false, problem: { title: "That didn’t work.", text: [error.message, error.detail].filter(Boolean).join("\n") } } }
          : Promise.reject(error);
      }
    }));
    if (answer === null) return;
    if (answer.status) return refuse(response, answer.status, answer.body.problem.text, answer.body);
    response.setHeader("Content-Type", "application/json; charset=utf-8");
    response.end(JSON.stringify(answer));
  }

  const url = `${origin}/#${token}`;
  if (open) await desktop.openInBrowser(url);
  return { url, token, port: actualPort, done, stop: () => server.stop() };
}

/** What the page can ask for. Each entry returns what the screens show afterwards. */
const ROUTES = {
  "GET /api/state": ({ flow }) => flow.snapshot().then((state) => ({ state })),

  "POST /api/save/read": ({ flow }) => flow.readForSaving(),
  "POST /api/save": ({ flow, body }) => flow.saveFile(body),
  "GET /api/transfer-file": async ({ flow, response }) => {
    const file = flow.state.save.file;
    if (!file) return { status: 404, body: { problem: { text: "There is no transfer file to download." } } };
    response.setHeader("Content-Type", "application/octet-stream");
    response.setHeader("Content-Disposition", `attachment; filename="${file.name.replace(/"/g, "")}"`);
    response.end(await readFile(file.path));
    return { handled: true };
  },

  /** The transfer file as the browser read it: dropped on the page, or chosen with its own chooser. */
  "POST /api/open": async ({ flow, url, request }) => {
    const name = safeName(url.searchParams.get("name"));
    // Kept under the name the person knows it by: it is what an undo, later, says it came from.
    const target = join(await flow.scratch(), name);
    await pipeline(request, createWriteStream(target));
    return flow.openTransferFile(target, name);
  },

  "POST /api/another": ({ flow }) => flow.startAnotherFile(),
  "POST /api/home": ({ flow }) => flow.goHome(),

  "POST /api/folder": ({ flow, body }) => flow.chooseFolder(body.old, body.path),
  "POST /api/look": async ({ flow, desktop, body }) => {
    // Without a folder, the system's own chooser is asked for one; the page shows a field to type
    // one in when there is no chooser on this system.
    const root = body.root?.trim();
    if (root) return flow.lookForFolders(root);
    const chosen = await desktop.pickFolder({ message: "Choose the folder that holds your projects on this computer" });
    return chosen.path ? flow.lookForFolders(chosen.path) : { chosen };
  },
  "POST /api/skip": ({ flow, body }) => flow.skip(body.mapped),
  "POST /api/unskip": ({ flow, body }) => flow.unskip(body.mapped),
  "POST /api/skip-all": ({ flow }) => flow.skipAllMissing(),
  "POST /api/pick-folder": ({ desktop, body }) => desktop.pickFolder({ message: body.message ?? "" }).then((answer) => ({ chosen: answer })),

  "POST /api/bring-over": ({ flow }) => flow.bringOver(),
  /** Points tasks already on this computer at their folders, found now: no file from the old computer is needed. */
  "POST /api/repair": ({ flow }) => flow.repairFolders(),
  "POST /api/undo": ({ flow, body }) => flow.undo(body.id),
  "POST /api/open-zcode": ({ desktop }) => desktop.openZCode().then((opened) => ({ opened })),
  "POST /api/refresh": ({ flow }) => flow.refreshBackups(),
  /** Shows, in the system's file browser, the folder an import's backup is kept in. Nothing else can be shown. */
  "POST /api/reveal": async ({ flow, desktop, body }) => {
    const backup = flow.state.backups.find((entry) => entry.id === body.backup);
    if (!backup) return { status: 404, body: { problem: { text: "There is no such copy to show." } } };
    await desktop.reveal(dirname(backup.dir));
    return { shown: true };
  },
  "POST /api/dismiss": ({ flow }) => flow.dismissProblem(),
};

function safeName(name) {
  const kept = basename(name ?? "").replace(/[^\w .-]/g, "_").trim();
  return kept || "transfer.zcodetransfer";
}

function refuse(response, status, text, body = null) {
  response.writeHead(status, { "Content-Type": body ? "application/json; charset=utf-8" : "text/plain; charset=utf-8" });
  response.end(body ? JSON.stringify(body) : `${text}\n`);
}

async function readJson(request) {
  const chunks = [];
  let size = 0;
  for await (const chunk of request) {
    size += chunk.length;
    if (size > JSON_LIMIT) throw new UserError("The page sent more than this version reads.");
    chunks.push(chunk);
  }
  const text = Buffer.concat(chunks).toString("utf8").trim();
  return text ? JSON.parse(text) : {};
}
