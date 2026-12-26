// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: 2026 Dan Park <dpark.sports@gmail.com>

// What ZCode Transfer needs beyond the command line, and the page itself. They run in the
// world test/e2e.mjs builds, with the same ids listed in SPEC.md: engine rules that the
// command line did not need yet (Windows paths, one transfer file, undo), the pieces the
// Mac app already had (finding folders, plain words), and the flow behind the screens as the
// browser asks for it over HTTP, against a stand-in for the desktop.

import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { mkdir, readFile, readdir, rm, writeFile } from "node:fs/promises";
import { request as httpRequest } from "node:http";
import { homedir } from "node:os";
import { dirname, join } from "node:path";
import { promisify } from "node:util";
import { listBackups, restoreBackup } from "../lib/backups.mjs";
import { runExport } from "../lib/export.mjs";
import { defaultRunningMarkers, defaultRunningProbes, runImport, tasksWithoutFolder } from "../lib/import.mjs";
import { createPathMapper, isWindowsPath } from "../lib/paths.mjs";
import { locateProjects } from "../lib/project-locator.mjs";
import { startApp } from "../lib/app/server.mjs";
import { defaultDataRoot } from "../lib/stores.mjs";
import { openTransferFile, suggestedTransferFileName, writeTransferFile } from "../lib/transfer-file.mjs";
import { plainWarnings } from "../lib/warnings.mjs";

const execFileAsync = promisify(execFile);

export function registerAppScenarios(test, world) {
  const { root, oldHome, oldPaths, newHome, archive, freshTarget, restoreOldComputer, importOptions, importedTarget, cli, cliImport, copyTree, doctor, insert, DatabaseSync, backgroundNotice, ownConversation, initGitRepo, rows, dump, rejects, ALPHA_REMOTE } = world;

  // ---- Engine rules the command line did not need yet -----------------------------------------

  test("IMP02c", "Windows paths match as Windows treats them: either slash, any letter case; the rest takes the target's slash", () => {
    const windows = createPathMapper([{ from: "C:\\Users\\anna", to: "C:\\Users\\anna2" }]);
    assert.equal(windows("C:\\Users\\anna\\Projects\\shop-api"), "C:\\Users\\anna2\\Projects\\shop-api");
    assert.equal(windows("c:\\users\\ANNA\\Projects\\shop-api"), "C:\\Users\\anna2\\Projects\\shop-api");
    assert.equal(windows("C:/Users/anna/Projects/shop-api"), "C:\\Users\\anna2\\Projects\\shop-api");
    assert.equal(windows("C:\\Users\\annex\\x"), "C:\\Users\\annex\\x");
    assert.equal(windows.ruleFor("c:\\users\\anna\\Projects")?.to, "C:\\Users\\anna2");
    // From one system to another, and back.
    assert.equal(createPathMapper([{ from: "/Users/anna/Projects", to: "D:\\anna2" }])("/Users/anna/Projects/shop-api"), "D:\\anna2\\shop-api");
    assert.equal(createPathMapper([{ from: "C:\\Users\\anna", to: "/home/anna2" }])("C:\\Users\\anna\\Projects\\shop-api"), "/home/anna2/Projects/shop-api");
    // A drive, or a share, as the folder that moved.
    assert.equal(createPathMapper([{ from: "C:\\", to: "D:\\" }])("C:\\x\\y"), "D:\\x\\y");
    assert.equal(createPathMapper([{ from: "\\\\old\\share\\work", to: "\\\\new\\share\\work" }])("\\\\old\\share\\work\\p"), "\\\\new\\share\\work\\p");
    // A Windows path and a POSIX one are never taken for each other.
    assert.equal(createPathMapper([{ from: "/Users/anna", to: "/x" }])("C:\\Users\\anna"), "C:\\Users\\anna");
    assert.equal(windows("/Users/anna/Projects"), "/Users/anna/Projects");
    assert.ok(isWindowsPath("C:\\x") && isWindowsPath("\\\\server\\share\\x") && !isWindowsPath("/Users/x"));
  });

  test("IMP04b", "the screens can let one missing folder through, and still hold the import for another", async () => {
    await freshTarget({ beta2: false });
    assert.equal((await runImport(importOptions({ apply: true, allowedUnresolved: ["/somewhere/else"] }))).applied, false);
    const allowed = await runImport(importOptions({ apply: true, allowedUnresolved: [world.newPaths.beta2] }));
    assert.equal(allowed.applied, true);
    // The task keeps the path the person chose for it, though the folder is not there.
    assert.equal(rows(world.newStores.tasksIndex, "tasks", "WHERE task_id = 'sess_t3-run'")[0].workspace_path, world.newPaths.beta2);
  });

  test("IMP17b", "a probe says ZCode is running as well as a lock file does; Windows has a probe, the others a lock", async () => {
    assert.equal(defaultRunningProbes("win32").length, 1);
    assert.deepEqual(defaultRunningProbes("darwin"), []);
    assert.deepEqual(defaultRunningProbes("linux"), []);
    assert.deepEqual(defaultRunningMarkers("win32", "/home/u"), []);
    assert.equal(defaultRunningMarkers("linux", "/home/u")[0], "/home/u/.config/ZCode/SingletonLock");
    await freshTarget();
    const apply = (runningProbes) => runImport(importOptions({ apply: true, allowRunning: false, runningMarkers: [], runningProbes }));
    await rejects(apply([async () => true]), /ZCode appears to be running/);
    assert.equal((await apply([async () => false])).applied, true);
  });

  test("IMP16b", "an import is put back from its backup, which then records that it was, so it is not offered twice", async () => {
    const { backupDir } = await importedTarget();
    assert.equal(rows(world.newStores.tasksIndex, "tasks").length, 6);
    const before = [dump(world.newStores.tasksIndex), dump(world.newStores.cliDb)];
    const backups = await listBackups(newHome);
    assert.deepEqual(backups.map((backup) => backup.dir), [backupDir]);
    assert.equal(backups[0].restoredAt, null);

    // A backup whose file does not match its record is refused, and nothing changes.
    const damaged = join(root, "damaged-backup");
    await copyTree(backupDir, damaged);
    await writeFile(join(damaged, "db.sqlite"), "not the database");
    await rejects(restoreBackup(newHome, { dir: damaged }), /does not match its recorded hash/);
    assert.deepEqual([dump(world.newStores.tasksIndex), dump(world.newStores.cliDb)], before);

    await restoreBackup(newHome, backups[0]);
    assert.equal(rows(world.newStores.tasksIndex, "tasks").length, 0);
    const after = await listBackups(newHome);
    assert.ok(after[0].restoredAt > 0, "the backup says it was put back");
  });

  test("IMP21", "one transfer file carries the export, and imports exactly as the folder does", async () => {
    // Taken while the old computer's folders are where they were, as a person would.
    await restoreOldComputer();
    const file = join(root, "ZCode Transfer 2026-12-25.zcodetransfer");
    const saved = await runExport({ zcodeHome: oldHome, out: file, includeAutomations: true });
    await freshTarget();
    assert.equal(saved.outDir, file);
    assert.ok(saved.transferFile);
    assert.deepEqual(Object.keys(saved.manifest.files).sort(), Object.keys(archive.manifest.files).sort());
    assert.equal((await saved.readJson("tasks.json")).tasks.length, 7);
    await rejects(runExport({ zcodeHome: oldHome, out: file }), /Output file exists/);

    const fromFile = await runImport(importOptions({ archive: file, apply: true }));
    assert.equal(fromFile.applied, true, JSON.stringify({ blocked: fromFile.plan.blocked, unresolved: fromFile.plan.unresolved, warnings: fromFile.plan.warnings, problem: fromFile.problem }, null, 1));
    assert.equal(fromFile.plan.counts.tasksImported, 6);
    assert.equal(fromFile.archive.root, file);
    const taskIds = rows(world.newStores.tasksIndex, "tasks").map((task) => task.task_id).sort();

    await freshTarget();
    await runImport(importOptions({ apply: true }));
    assert.deepEqual(rows(world.newStores.tasksIndex, "tasks").map((task) => task.task_id).sort(), taskIds);

    // Damaged, or not a transfer file at all: refused in words.
    const broken = join(root, "broken.zcodetransfer");
    await writeFile(broken, "not a transfer file");
    await rejects(runImport(importOptions({ archive: broken })), /is not a transfer file/);
    const doctored = join(root, "doctored");
    await copyTree(archive.outDir, doctored);
    await writeFile(join(doctored, "tasks.json"), `${(await readFile(join(doctored, "tasks.json"), "utf8"))} `);
    const tampered = join(root, "tampered.zcodetransfer");
    await writeTransferFile(doctored, tampered);
    await rejects(runImport(importOptions({ archive: tampered })), /does not match its manifest hash/);

    // Read back what was written: a transfer file is a zip with one folder at the top.
    assert.deepEqual([...(await readNames(file))].slice(0, 2), ["automations.json", "manifest.json"]);
  });

  test("IMP21b", "a transfer file packed by another zip tool is read too, folder entries and all", async () => {
    if (process.platform !== "darwin") return; // `zip` is on every Mac; elsewhere this tool's own writer is what is read.
    const packed = join(root, "packed");
    await mkdir(packed, { recursive: true });
    await copyTree(archive.outDir, join(packed, "export"));
    const file = join(root, "by-zip.zip");
    await execFileAsync("zip", ["-q", "-r", file, "export"], { cwd: packed });
    await freshTarget();
    const plan = await runImport(importOptions({ archive: file }));
    assert.equal(plan.plan.counts.tasksImported, 6);
    // The folders the zip lists on their own are not "files nobody listed".
    assert.deepEqual(plan.plan.warnings, []);
  });

  test("CLI07", "the command line writes one transfer file, and reads it back", async () => {
    await restoreOldComputer();
    const file = join(root, "cli", "ZCode Transfer 2026-12-25.zcodetransfer");
    const saved = await cli(["export", "--zcode-home", oldHome, "--out", file, "--include-automations"]);
    assert.equal(saved.code, 0, saved.stderr);
    assert.match(saved.stdout, /Export written to .*\.zcodetransfer/);
    assert.match(saved.stdout, /Next: move the file to the new computer/);
    await freshTarget();
    const plan = await cliImport(["--json"], importOptions({ archive: file }));
    assert.equal(plan.code, 0, plan.stderr);
    assert.equal(JSON.parse(plan.stdout).counts.tasksImported, 6);
  });

  test("APP03", "the data root is where ZCode itself keeps it: ~/.zcode, or under ZCODE_DATA_BASE_DIR", () => {
    assert.equal(defaultDataRoot({ ZCODE_DATA_BASE_DIR: " /somewhere/else " }), join("/somewhere/else", ".zcode"));
    assert.equal(defaultDataRoot({ ZCODE_DATA_BASE_DIR: "" }), join(homedir(), ".zcode"));
    assert.equal(defaultDataRoot({}), join(homedir(), ".zcode"));
    assert.equal(suggestedTransferFileName(new Date(2026, 11, 25)), "ZCode Transfer 2026-12-25.zcodetransfer");
  });

  // ---- What the Mac app already had -----------------------------------------------------------

  test("APP01", "every report of the engine is said in plain words, or left to the screens", () => {
    const reports = [
      "2 task(s) belonged to removed or remote projects and are exported as uncategorized.",
      "1 task(s) were running at export time and are exported as idle.",
      "Not carried by this prototype: tool_usage=1 rows of workflow journals and usage records.",
      "3 CLI session(s) have no task row and were not exported.",
      "2 session_input row(s) have an id this computer already has for another conversation, and are imported under new ids.",
      "2 folders on this Mac share the git remote of /old/beta; add --map to choose one.",
      "This ZCode has no task_group_members table; 4 row(s) are dropped.",
      "2 path(s) do not exist on this computer. Add --map OLD=NEW for each, or pass --allow-unresolved to keep the old paths.",
      "meta_json of task sess_t1 is not valid JSON; kept as is.",
      "File not listed in the manifest was ignored: sessions/extra.json",
      "Something no one has worded yet.",
    ];
    assert.deepEqual(plainWarnings(reports), [
      "1 task was still running when the file was saved. It comes over as not running.",
      "Usage statistics and workflow logs are not in the file.",
      "3 conversations from the command line have no task in ZCode, and are not in the file.",
      "2 queued messages in the file have the same id as ones already on this computer. They come over under new ids; nothing here is replaced.",
      "The ZCode on this computer has no place for 4 entries of the file (“task_group_members”), so they are left out.",
      "The extra details saved with one task are not in their usual form. They are brought over as they are.",
      "Something that is not part of the transfer file was inside it (“extra.json”). It was ignored.",
      "Something no one has worded yet.",
    ]);
    assert.deepEqual(plainWarnings(["This ZCode has no task_groups table; 1 row(s) are dropped."]), [
      "The ZCode on this computer has no place for 1 entry of the file (“task_groups”), so it is left out.",
    ]);
    assert.deepEqual(plainWarnings(["1 session_input row(s) have an id this computer already has for another conversation, and are imported under new ids."]), [
      "1 queued message in the file has the same id as one already on this computer. It comes over under a new id; nothing here is replaced.",
    ]);
  });

  test("APP02", "missing project folders are found by git remote, then by a name only one folder has; anything unclear is left alone", async () => {
    const home = join(root, "locate", "home");
    const make = (path, remote) => initGitRepo(join(home, path), remote);
    await make("Dev/alpha", ALPHA_REMOTE);
    await make("Dev/oss/gamma", "git@example.com:anna/two.git");
    await make("Elsewhere/gamma", "git@example.com:anna/two.git"); // two folders, one remote: not a match
    await make("Dev/zeta", "git@example.com:anna/zeta.git");
    for (const path of ["Dev/beta", "Dev/node_modules/delta", "Dev/deep/deeper/deepest/deeperer/epsilon"]) {
      await mkdir(join(home, path), { recursive: true });
    }
    const found = await locateProjects(
      [
        { path: "/old/alpha", remote: ALPHA_REMOTE },
        { path: "/old/two", remote: "git@example.com:anna/two.git" },
        { path: "/old/beta", remote: null },
        { path: "/old/delta", remote: null },
        { path: "/old/epsilon", remote: null },
        { path: "/old/zeta", remote: "git@example.com:anna/zeta.git" },
        { path: "/old/other/zeta", remote: null }, // the folder of that name is taken already
      ],
      { root: home },
    );
    assert.deepEqual(
      Object.fromEntries([...found.matches].map(([old, match]) => [old, [match.how, match.folder.slice(home.length)]])),
      {
        "/old/alpha": ["same git remote", "/Dev/alpha"],
        "/old/beta": ["same folder name", "/Dev/beta"],
        "/old/zeta": ["same git remote", "/Dev/zeta"],
      },
    );
    assert.ok(found.foldersSearched >= 8, `${found.foldersSearched} folders looked at`);
    await rejects(locateProjects([], { root: join(root, "locate", "nowhere") }), /is not a folder/);
  });

  // ---- The page, as the browser asks for it ---------------------------------------------------

  /** The desktop as far as the flow is concerned, with canned answers. */
  function fakeDesktop(dataRoot, state = { running: false, opened: 0 }) {
    state.revealed ??= [];
    return {
      platform: process.platform,
      dataRoot,
      runningMarkers: [],
      runningProbes: [],
      isZCodeRunning: async () => state.running,
      openZCode: async () => {
        state.opened += 1;
        return true;
      },
      pickFolder: async () => (state.folderAnswer ? { path: state.folderAnswer } : { cancelled: true }),
      openInBrowser: async () => {},
      reveal: async (path) => {
        state.revealed.push(path);
      },
    };
  }

  /** The app without a browser: a server on a free port, and a way to call it as the page does. */
  async function openApp(desktop, state, { byeGraceMs = 40 } = {}) {
    const index = apps.length;
    const app = await startApp({ desktop, open: false, workRoot: join(root, "work", `w${index}`), byeGraceMs });
    const call = (method, path, body, headers = {}) =>
      fetch(`http://127.0.0.1:${app.port}${path}`, {
        method,
        headers: {
          Authorization: `Bearer ${app.token}`,
          ...(body === undefined || Buffer.isBuffer(body) ? {} : { "Content-Type": "application/json" }),
          ...headers,
        },
        body: body === undefined ? undefined : Buffer.isBuffer(body) ? body : JSON.stringify(body),
      }).then(async (response) => ({
        status: response.status,
        body: response.headers.get("content-type")?.includes("json") ? await response.json() : Buffer.from(await response.arrayBuffer()),
      }));
    const running = { app, call, state, workRoot: join(root, "work", `w${index}`), close: () => app.stop() && app.done };
    apps.push(running);
    return running;
  }
  const apps = [];
  /** Asks without the token, as anything but the page would. */
  const plain = (method, path, body, at = apps[0].app) =>
    fetch(`http://127.0.0.1:${at.port}${path}`, { method, body }).then(async (response) => ({
      status: response.status,
      text: await response.text(),
      headers: response.headers,
    }));

  test("APP10", "the page is served on this computer only, to the tab that holds the token", async () => {
    const { app, call } = await openApp(fakeDesktop(join(root, "nowhere", ".zcode")));
    const page = await plain("GET", "/");
    assert.equal(page.status, 200);
    assert.match(page.text, /<html/);
    assert.match(page.headers.get("content-security-policy"), /frame-ancestors 'none'/);
    assert.match(await plain("GET", "/app.js").then((answer) => answer.text), /use strict/);

    assert.equal((await call("GET", "/api/state", undefined, { Authorization: "" })).status, 401);
    assert.equal((await call("GET", "/api/state", undefined, { Authorization: "Bearer not-it" })).status, 401);
    assert.equal((await call("POST", "/api/dismiss", {}, { Origin: "https://example.com" })).status, 403);
    assert.equal((await call("GET", "/api/nothing")).status, 404);
    // Another site naming itself as this one: refused.
    const forgedHost = await new Promise((resolve, reject) => {
      const ask = httpRequest(`http://127.0.0.1:${app.port}/api/state`, { headers: { Host: "example.com", Authorization: `Bearer ${app.token}` } }, (response) => {
        response.resume();
        resolve(response.statusCode);
      });
      ask.on("error", reject);
      ask.end();
    });
    assert.equal(forgedHost, 403);
    assert.equal((await plain("POST", "/api/bye", JSON.stringify({ token: "nope" }))).status, 401);

    // The page says goodbye as it closes, and that ends the run.
    assert.equal((await plain("POST", "/api/bye", JSON.stringify({ token: app.token }))).status, 200);
    assert.equal(await app.done, 0);

    // It says so on a reload too, and comes straight back: the run goes on. Only a page that stays
    // gone ends it.
    const reloaded = await openApp(fakeDesktop(join(root, "nowhere", ".zcode")), undefined, { byeGraceMs: 700 });
    assert.equal((await plain("POST", "/api/bye", JSON.stringify({ token: reloaded.app.token }), reloaded.app)).status, 200);
    assert.equal((await reloaded.call("GET", "/api/state")).status, 200);
    const settled = await Promise.race([reloaded.app.done.then(() => true), new Promise((resolve) => setTimeout(() => resolve(false), 1000))]);
    assert.equal(settled, false, "a page that came back in time keeps the app running");
    assert.equal((await plain("POST", "/api/bye", JSON.stringify({ token: reloaded.app.token }), reloaded.app)).status, 200);
    assert.equal(await reloaded.app.done, 0);

    // Everything the page asks for is something the app answers: no route that only the page knows.
    const pageSource = await readFile(new URL("../web/app.js", import.meta.url), "utf8");
    const asked = new Set();
    for (const match of pageSource.matchAll(/\b(?:send|step)\(\s*"(GET|POST)",\s*[`"](\/api\/[a-z-]+)/g)) asked.add(`${match[1]} ${match[2]}`);
    assert.ok(asked.size >= 18, `${asked.size} routes asked for`);
    const known = await openApp(fakeDesktop(join(root, "nowhere", ".zcode")));
    for (const route of asked) {
      const [method, path] = route.split(" ");
      const answer = await known.call(method, path, method === "GET" ? undefined : {});
      assert.notEqual(answer.body?.problem?.text, "Not found.", route);
    }
    await known.close();
    apps.length = 0;
  });

  test("APP11", "saving shows what there is, then hands the browser one file that holds all of it", async () => {
    const dataRoot = join(root, "app-old", ".zcode");
    await mkdir(join(root, "app-old"), { recursive: true });
    await copyTree(oldHome, dataRoot);
    const running = await openApp(fakeDesktop(dataRoot));
    const { call, close } = running;

    let answer = await call("POST", "/api/save/read", {});
    assert.equal(answer.body.state.save.stage, "ready");
    const { summary } = answer.body.state.save;
    assert.deepEqual(summary.projects.map((project) => [project.name, project.taskCount]), [["alpha", 3], ["beta", 1]]);
    assert.equal(summary.uncategorizedTasks, 3);
    assert.equal(summary.automations, 1, "counted in the preview, before deciding whether they travel");
    assert.deepEqual(answer.body.state.save.warnings, [
      "1 task was still running when the file was saved. It comes over as not running.",
      "Usage statistics and workflow logs are not in the file.",
      "1 conversation from the command line has no task in ZCode, and is not in the file.",
    ]);

    answer = await call("POST", "/api/save", { includeAutomations: false });
    const { save } = answer.body.state;
    assert.equal(save.stage, "saved", JSON.stringify(answer.body.state.problem));
    assert.match(save.file.name, /^ZCode Transfer \d{4}-\d{2}-\d{2}\.zcodetransfer$/);
    assert.ok(save.file.bytes > 0);
    const download = await call("GET", "/api/transfer-file");
    assert.equal(download.status, 200);
    // What the browser got is a whole export, and without the automations.
    const downloaded = join(root, "downloaded.zcodetransfer");
    await writeFile(downloaded, download.body);
    await freshTarget();
    const opened = await runImport(importOptions({ archive: downloaded }));
    assert.equal(opened.plan.counts.tasksImported, 6);
    assert.equal(opened.archive.listFiles("automations.json").length, 0);
    // No copy of anything is left behind, only the file itself…
    const left = await workFiles(running);
    assert.equal(left.length, 1, left.join("\n"));
    assert.ok(left[0].endsWith(save.file.name));
    // …and once the person leaves the screen, not even that: the browser has the file by now.
    answer = await call("POST", "/api/home", {});
    assert.equal(answer.body.state.save.stage, "idle");
    assert.deepEqual(await workFiles(running), []);
    await close();

    // Where ZCode has never run, saving says so.
    const bare = await openApp(fakeDesktop(join(root, "nowhere", ".zcode")));
    answer = await bare.call("POST", "/api/save/read", {});
    assert.equal(answer.body.state.save.stage, "failed");
    assert.equal(answer.body.state.problem.title, "ZCode hasn’t been set up on this computer yet.");
    await bare.close();
  });

  test("APP12", "bringing over shows what will happen, finds the folders, insists ZCode is quit, and can be undone", async () => {
    const dataRoot = await appComputer();
    const state = { running: false, opened: 0 };
    const { call, close, workRoot } = await openApp(fakeDesktop(dataRoot, state));
    const tasks = () => rows(join(dataRoot, "v2", "tasks-index.sqlite"), "tasks");

    let answer = await upload(call, "ZCode Transfer 2026-12-25.zcodetransfer");
    let flow = answer.body.state.bringOver;
    assert.equal(flow.stage, "reviewing", JSON.stringify(answer.body.state.problem));
    assert.equal(flow.missing, 3);
    assert.deepEqual(
      flow.projects.map((project) => [project.name, project.joinsExisting, project.arrivesAs]),
      [["alpha", "alpha", null], ["beta", null, "beta (imported)"]],
    );
    assert.equal(flow.projects[0].folders[0].how, "same git remote");
    // A task's own folder inside ZCode's is found by the data root rule.
    assert.equal(flow.looseFolders[0].how, "inside ZCode’s own folder");
    assert.deepEqual(flow.warnings, []);
    assert.equal(flow.fileName, "ZCode Transfer 2026-12-25.zcodetransfer");

    // Nothing happens while a folder is missing.
    answer = await call("POST", "/api/bring-over", {});
    assert.equal(answer.body.state.bringOver.stage, "reviewing");
    assert.equal(tasks().length, 0);

    // Where a folder is typed in, one that is not there is refused in words, and nothing changes.
    answer = await call("POST", "/api/folder", { old: world.oldPaths.beta, path: join(root, "nowhere", "at", "all") });
    assert.equal(answer.status, 400);
    assert.match(answer.body.problem.text, /^There is no folder at /);
    assert.equal(answer.body.problem.title, "That didn’t work.");
    assert.equal((await call("GET", "/api/state")).body.state.bringOver.missing, 3);

    // A folder can be agreed to be left without, one at a time or all together, and taken back.
    const everyFolder = (state) => [...state.bringOver.projects.flatMap((project) => project.folders), ...state.bringOver.looseFolders];
    answer = await call("POST", "/api/skip", { mapped: world.oldPaths.alphaExtra });
    assert.equal(answer.body.state.bringOver.missing, 2);
    answer = await call("POST", "/api/unskip", { mapped: world.oldPaths.alphaExtra });
    assert.equal(answer.body.state.bringOver.missing, 3);
    answer = await call("POST", "/api/skip-all", {});
    assert.equal(answer.body.state.bringOver.missing, 0);
    assert.deepEqual(everyFolder(answer.body.state).filter((folder) => folder.skipped).map((folder) => folder.original).sort(), [world.oldPaths.alphaExtra, world.oldPaths.beta, world.oldPaths.removedRepo].sort());
    for (const { original } of everyFolder(answer.body.state).filter((folder) => folder.skipped)) {
      answer = await call("POST", "/api/unskip", { mapped: original });
    }
    assert.equal(answer.body.state.bringOver.missing, 3);

    // Looking in the right folder finds two of them by name; the last is chosen by hand.
    state.folderAnswer = dirname(dataRoot);
    answer = await call("POST", "/api/look", {});
    assert.equal(answer.body.state.bringOver.missing, 1);
    assert.match(answer.body.state.bringOver.searchNote, /^Found 2 of the missing folders in .*app-new by looking at \d+ folders\./);
    const byName = everyFolder(answer.body.state).find((folder) => folder.original === world.oldPaths.alphaExtra);
    assert.deepEqual([byName.mapped, byName.found, byName.how], [join(dirname(dataRoot), "alpha-extra"), true, "same folder name"]);
    answer = await call("POST", "/api/folder", { old: world.oldPaths.beta, path: join(dirname(dataRoot), "beta2") });
    assert.equal(answer.body.state.bringOver.missing, 0);

    // ZCode is open: nothing is written until it is quit.
    state.running = true;
    answer = await call("POST", "/api/bring-over", {});
    assert.equal(answer.body.state.problem.title, "ZCode is still open.");
    assert.equal(tasks().length, 0);
    state.running = false;

    answer = await call("POST", "/api/bring-over", {});
    flow = answer.body.state.bringOver;
    assert.equal(flow.stage, "done", JSON.stringify(answer.body.state.problem));
    assert.equal(flow.resultTasks, 6);
    assert.equal(tasks().length, 6);
    const backup = flow.backup;
    assert.ok(backup?.dir, "the import's backup is shown");
    assert.equal(backup.parent, dirname(backup.dir), "with the folder that holds it, to show it");
    assert.deepEqual(answer.body.state.backups.map((entry) => entry.dir), [backup.dir]);
    // The folder a backup is kept in can be shown; nothing else can be.
    assert.equal((await call("POST", "/api/reveal", { backup: join(root, "elsewhere") })).status, 404);
    assert.equal((await call("POST", "/api/reveal", { backup: backup.id })).body.shown, true);
    assert.deepEqual(state.revealed, [backup.parent]);

    // The same file again, its folders shown where they were put, has nothing new: ZCode is left
    // open and nothing is written.
    answer = await call("POST", "/api/another", {});
    assert.equal(answer.body.state.bringOver.stage, "choosing");
    answer = await upload(call, "ZCode Transfer 2026-12-25.zcodetransfer");
    // A new file starts with no folder chosen for it: what was chosen before was for the file before.
    const whereItWent = new Map([
      [world.oldPaths.alphaExtra, join(dirname(dataRoot), "alpha-extra")],
      [world.oldPaths.beta, join(dirname(dataRoot), "beta2")],
      [world.oldPaths.removedRepo, join(dirname(dataRoot), "removed-repo")],
    ]);
    const stillMissing = everyFolder(answer.body.state).filter((folder) => !folder.found && !folder.skipped);
    assert.ok(stillMissing.some((folder) => folder.original === world.oldPaths.beta), "the folder chosen by hand is asked for again");
    for (const { original } of stillMissing) answer = await call("POST", "/api/folder", { old: original, path: whereItWent.get(original) });
    assert.equal(answer.body.state.bringOver.missing, 0);
    assert.equal(answer.body.state.bringOver.nothingToDo, true, JSON.stringify(answer.body.state.bringOver));
    state.running = true;
    answer = await call("POST", "/api/bring-over", {});
    assert.equal(answer.body.state.bringOver.stage, "done");
    assert.equal(answer.body.state.bringOver.backup, null);
    state.running = false;

    // Undone: ZCode is back to how it was, and the import is nothing left to undo.
    answer = await call("POST", "/api/undo", { id: backup.dir });
    assert.equal(answer.body.state.problem, null);
    assert.equal(tasks().length, 0);
    assert.equal(answer.body.state.bringOver.stage, "choosing");
    assert.match(answer.body.state.undoNote, /^Undone\. ZCode is back/);
    assert.deepEqual(answer.body.state.backups, []);
    assert.ok((await listBackups(dataRoot))[0].restoredAt !== null);
    // The copy of the file the page handed over is gone.
    assert.deepEqual(await workFiles({ workRoot }), []);
    assert.equal(state.opened, 0, "the page opens ZCode itself, when the person asks");
    await close();
  });

  test("APP13", "a file that is not a transfer file is refused in plain words, and nothing changes", async () => {
    const dataRoot = await appComputer();
    const { call, close } = await openApp(fakeDesktop(dataRoot));
    const answer = await call("POST", "/api/open?name=broken.zcodetransfer", Buffer.from("not a transfer file"));
    assert.equal(answer.body.state.bringOver.stage, "choosing");
    // Said with the name the person knows the file by, not by where the app's copy of it is.
    assert.equal(answer.body.state.problem.text, "broken.zcodetransfer is not a transfer file: it is too short.");
    assert.equal(rows(join(dataRoot, "v2", "tasks-index.sqlite"), "tasks").length, 0);
    assert.equal((await call("POST", "/api/dismiss", {})).body.state.problem, null);
    await close();
  });

  test("APP14", "a file whose queued message has the id of one already here is brought over anyway, and says so first", async () => {
    const dataRoot = await appComputer();
    // ZCode numbers the notices of finished background tasks from 1 again on every computer, so this computer has
    // a `runtime_command_6` of its own.
    const cliDb = join(dataRoot, "cli", "db", "db.sqlite");
    const mine = new DatabaseSync(cliDb);
    try {
      ownConversation(mine, join(dirname(dataRoot), "alpha"), ["runtime_command_6"]);
    } finally {
      mine.close();
    }
    const notices = join(root, "app-notices");
    await copyTree(archive.outDir, notices);
    await doctor(notices, "sessions/sess_t3-run.json", (text) => {
      const content = JSON.parse(text);
      (content.session_input ??= []).push(backgroundNotice("runtime_command_6", "sess_t3-run"));
      return JSON.stringify(content);
    });
    const packed = join(root, "notices.zcodetransfer");
    await writeTransferFile(notices, packed);

    const { call, close } = await openApp(fakeDesktop(dataRoot));
    let answer = await call("POST", "/api/open?name=notices.zcodetransfer", await readFile(packed));
    assert.equal(answer.body.state.bringOver.stage, "reviewing", JSON.stringify(answer.body.state.problem));
    // Said in the review, before anything is written.
    assert.deepEqual(answer.body.state.bringOver.warnings, [
      "1 queued message in the file has the same id as one already on this computer. It comes over under a new id; nothing here is replaced.",
    ]);
    // The folders that are not here are left as they are, as the person may choose.
    answer = await call("POST", "/api/skip-all", {});
    assert.equal(answer.body.state.bringOver.missing, 0);
    answer = await call("POST", "/api/bring-over", {});
    assert.equal(answer.body.state.bringOver.stage, "done", JSON.stringify(answer.body.state.problem));
    assert.equal(answer.body.state.bringOver.resultTasks, 6);
    // The notice is here under a new id; this computer's own `runtime_command_6` is still its own.
    assert.deepEqual(
      rows(cliDb, "session_input", "ORDER BY session_id").map((row) => [row.id, row.session_id]),
      [
        ["runtime_command_6", "sess_mine"],
        ["i1", "sess_t1-main"],
        ["runtime_command_6:sess_t3-run", "sess_t3-run"],
      ],
    );
    await close();
  });

  test("APP15", "a project brought over without its folder gets no new task, and the page says so; once the folder is here, the same file points it at the folder", async () => {
    const dataRoot = await appComputer();
    const index = join(dataRoot, "v2", "tasks-index.sqlite");
    const { call, close } = await openApp(fakeDesktop(dataRoot));

    // The person goes on without the folders, as they may.
    let answer = await upload(call, "ZCode Transfer 2026-12-25.zcodetransfer");
    answer = await call("POST", "/api/skip-all", {});
    let flow = answer.body.state.bringOver;
    // ZCode starts no new task in a project whose main folder is not here: beta is the one.
    assert.equal(flow.noFolderHere, 1);
    assert.equal(flow.pointedNow, 0);
    answer = await call("POST", "/api/bring-over", {});
    flow = answer.body.state.bringOver;
    assert.equal(flow.stage, "done", JSON.stringify(answer.body.state.problem));
    assert.equal(flow.resultTasks, 6);
    assert.equal(flow.noFolderHere, 1, "said again when it is done, with how to mend it");
    const betaID = rows(index, "projects", "WHERE name = 'beta (imported)'")[0].project_id;
    assert.equal(rows(index, "project_roots", "WHERE project_id = ?", betaID)[0].root_path, world.oldPaths.beta);

    // The folder has arrived since, somewhere else on this computer, and the person says where.
    const arrived = join(dirname(dataRoot), "beta-arrived");
    await mkdir(arrived, { recursive: true });
    answer = await call("POST", "/api/another", {});
    answer = await upload(call, "ZCode Transfer 2026-12-25.zcodetransfer");
    answer = await call("POST", "/api/folder", { old: world.oldPaths.beta, path: arrived });
    flow = answer.body.state.bringOver;
    // Nothing is imported again; what is here is pointed at its folder.
    assert.equal(flow.pointedNow, 1);
    assert.equal(flow.noFolderHere, 0);
    // The project keeps its id, so it is the same project, not a second one.
    assert.deepEqual(
      flow.projects.map((project) => [project.name, Boolean(project.pointed)]),
      [
        ["alpha", false],
        ["beta", true],
      ],
    );
    for (const original of [world.oldPaths.alphaExtra, world.oldPaths.removedRepo]) answer = await call("POST", "/api/skip", { mapped: original });
    assert.equal(answer.body.state.bringOver.missing, 0);
    answer = await call("POST", "/api/bring-over", {});
    flow = answer.body.state.bringOver;
    assert.equal(flow.stage, "done", JSON.stringify(answer.body.state.problem));
    assert.equal(flow.resultTasks, 0);
    assert.equal(flow.resultPointed, 1);

    // The project and its task are pointed at the folder, under the names and ids they already had.
    assert.equal(rows(index, "projects").length, 3);
    assert.equal(rows(index, "tasks").length, 6);
    assert.equal(rows(index, "project_roots", "WHERE project_id = ?", betaID)[0].root_path, arrived);
    assert.equal(rows(index, "tasks", "WHERE task_id = 'sess_t3-run'")[0].workspace_path, arrived);
    assert.equal(rows(join(dataRoot, "cli", "db", "db.sqlite"), "session", "WHERE id = 'sess_t3-run'")[0].directory, arrived);

    // A third time: everything is where it should be.
    answer = await call("POST", "/api/another", {});
    answer = await upload(call, "ZCode Transfer 2026-12-25.zcodetransfer");
    answer = await call("POST", "/api/skip-all", {});
    assert.equal(answer.body.state.bringOver.pointedNow, 0);
    assert.equal(answer.body.state.bringOver.nothingToDo, true);
    await close();
  });

  test("APP16", "tasks brought over without their folder are counted where a file is opened, and are pointed at their folders without the old computer's file", async () => {
    const dataRoot = await appComputer();
    const index = join(dataRoot, "v2", "tasks-index.sqlite");
    const state = { running: false, opened: 0 };
    const { call, close, workRoot } = await openApp(fakeDesktop(dataRoot, state), state);
    let answer = await upload(call, "ZCode Transfer 2026-12-25.zcodetransfer");
    assert.deepEqual(answer.body.state.withoutFolder, { taskCount: 0, projectCount: 0 }, "nothing is here yet");

    // The person goes on without the folders.
    answer = await call("POST", "/api/skip-all", {});
    answer = await call("POST", "/api/bring-over", {});
    assert.equal(answer.body.state.bringOver.stage, "done", JSON.stringify(answer.body.state.problem));
    // Said on the screen where a file is opened, in the engine's own counts: the project without its main folder, and
    // every task without its folder.
    const { taskCount, projectCount, folders } = await tasksWithoutFolder(dataRoot);
    assert.equal(projectCount, 1);
    assert.ok(taskCount >= 1, folders.map((folder) => folder.path).join(", "));
    assert.deepEqual(answer.body.state.withoutFolder, { taskCount, projectCount });

    // One of the folders arrives. No file from the old computer is at hand, and none is needed.
    const arrived = join(dirname(dataRoot), "beta-arrived");
    await mkdir(arrived, { recursive: true });
    answer = await call("POST", "/api/repair", {});
    let flow = answer.body.state.bringOver;
    assert.equal(flow.stage, "reviewing", JSON.stringify(answer.body.state.problem));
    assert.match(flow.fileName, /^ZCode Transfer \d{4}-\d{2}-\d{2}\.zcodetransfer$/);
    answer = await call("POST", "/api/folder", { old: world.oldPaths.beta, path: arrived });
    answer = await call("POST", "/api/skip-all", {});
    assert.equal(answer.body.state.bringOver.missing, 0);
    answer = await call("POST", "/api/bring-over", {});
    flow = answer.body.state.bringOver;
    assert.equal(flow.stage, "done", JSON.stringify(answer.body.state.problem));
    // Nothing is imported twice: the task that was here is pointed at its folder.
    assert.equal(flow.resultTasks, 0);
    assert.equal(flow.resultPointed, 1);
    assert.equal(rows(index, "projects").length, 3);
    assert.equal(rows(index, "tasks", "WHERE task_id = 'sess_t3-run'")[0].workspace_path, arrived);

    // What is mended is no longer counted; what is not still is.
    const left = await tasksWithoutFolder(dataRoot);
    assert.ok(left.taskCount < taskCount);
    assert.deepEqual((await call("GET", "/api/state")).body.state.withoutFolder, { taskCount: left.taskCount, projectCount: left.projectCount });

    // The file that was saved to mend it is not left behind.
    answer = await call("POST", "/api/another", {});
    assert.deepEqual(await workFiles({ workRoot }), []);
    await close();
  });

  /** A new computer for the page to bring a file over to, apart from the one the other scenarios use. */
  async function appComputer() {
    await freshTarget();
    // The new computer as a person has it: ZCode's data, and the project folders beside it.
    const user = join(root, "app-new");
    await rm(user, { recursive: true, force: true });
    await copyTree(dirname(newHome), user);
    return join(user, ".zcode");
  }

  /** Hands the page's copy of a transfer file to the server, as dropping it on the page does. */
  async function upload(call, name) {
    const file = join(root, "upload.zcodetransfer");
    await writeTransferFile(archive.outDir, file);
    return call("POST", `/api/open?name=${encodeURIComponent(name)}`, await readFile(file));
  }

  /** What one run of the app left in its work folder: the transfer file while it is offered, and nothing else, ever. */
  async function workFiles(running) {
    const entries = await readdir(running.workRoot, { recursive: true, withFileTypes: true }).catch(() => []);
    return entries.filter((entry) => entry.isFile()).map((entry) => join(entry.parentPath ?? entry.path, entry.name));
  }
  /** Every name a transfer file lists, as the tool reads them (its top folder taken off). */
  async function readNames(file) {
    return (await openTransferFile(file)).listFiles();
  }
}
