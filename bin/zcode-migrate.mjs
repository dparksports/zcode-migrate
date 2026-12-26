#!/usr/bin/env node
// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: 2026 Dan Park <dpark.sports@gmail.com>

import { join, resolve } from "node:path";
import { startApp } from "../lib/app/server.mjs";
import { UserError } from "../lib/errors.mjs";
import { runExport } from "../lib/export.mjs";
import { runImport, summarize } from "../lib/import.mjs";
import { defaultDataRoot } from "../lib/stores.mjs";

const HELP = `zcode-migrate — move ZCode projects, tasks and their conversations to another computer.

Usage
  zcode-migrate export [--zcode-home DIR] [--out DIR_OR_FILE] [--metadata-only] [--include-automations] [--force]
  zcode-migrate import --archive DIR_OR_FILE [--zcode-home DIR] [--map OLD=NEW]... [--apply]
                      [--allow-running] [--allow-unresolved] [--allow-newer-source]
  zcode-migrate app [--port N] [--no-open]

  --zcode-home DIR       ZCode data root (default ~/.zcode, or ZCODE_DATA_BASE_DIR/.zcode). Set it if you moved the data directory in Settings.
  --out DIR              Export destination (default ./zcode-export-<date>): a folder, which must be empty unless
                         --force; or a file ending in .zcodetransfer, the one file the ZCode Transfer apps open.
  --metadata-only        Export projects and tasks without conversations.
  --include-automations  Also export automation definitions (they import paused).
  --archive DIR          The export to import: its folder, or one .zcodetransfer file.
  --map OLD=NEW          Rewrite a folder path. Repeatable; longest match wins.
  --apply                Write. Without it, import only prints the plan and touches nothing.
  --allow-running        Import even if ZCode appears to be running.
  --allow-unresolved     Import even if some folders do not exist on this computer.
  --allow-newer-source   Import an export made by a newer ZCode (unsupported).
  --json                 Print the result as JSON.

  app [--port N] [--no-open]
                         ZCode Transfer: the same two steps as a page in your browser, in plain words,
                         for someone who would rather not read this. --no-open prints the page's
                         address instead of opening the browser.

Examples
  On the old computer
    zcode-migrate export
  On the new computer (after starting and quitting ZCode once)
    zcode-migrate import --archive ~/Desktop/zcode-export-2026-12-24 --map /Users/anna=/Users/anna2
    zcode-migrate import --archive ~/Desktop/zcode-export-2026-12-24 --map /Users/anna=/Users/anna2 --apply
  On Windows
    zcode-migrate import --archive "ZCode Transfer 2026-12-25.zcodetransfer" --map C:\\Users\\anna=D:\\Users\\anna2 --apply
`;

async function main(argv) {
  if (argv.includes("--help") || argv.includes("-h") || argv.length === 0) {
    process.stdout.write(HELP);
    return 0;
  }
  const options = parseArgs(argv);

  if (options.command === "export") {
    const out = options.out ?? resolve(`zcode-export-${new Date().toISOString().slice(0, 10)}`);
    const result = await runExport({ ...options, zcodeHome: options.zcodeHome ?? defaultDataRoot(), out });
    if (options.json) printJson({ out: result.outDir, ...result.manifest });
    else await printExport(result);
    return 0;
  }

  if (options.command === "import") {
    if (!options.archive) throw new UserError("import needs --archive DIR");
    const result = await runImport({ ...options, zcodeHome: options.zcodeHome ?? defaultDataRoot() });
    if (options.json) printJson(summarize(result));
    else printImport(result);
    return result.applied ? 0 : result.plan.blocked ? 1 : 0;
  }

  if (options.command === "app") {
    // The page is the app; this process serves it until the person closes the tab.
    const app = await startApp({ port: Number(options.port ?? 0), open: !options["no-open"] });
    // When the browser was not opened for the person, the page has to be pointed at by hand.
    if (options["no-open"]) process.stdout.write(`ZCode Transfer is at ${app.url}\n`);
    return app.done;
  }

  throw new UserError(`Unknown command "${options.command}". Run with --help for usage.`, { detail: "" });
}

function parseArgs(argv) {
  const options = { map: [] };
  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i];
    const value = () => {
      if (i + 1 >= argv.length) throw new UserError(`${arg} needs a value`);
      return argv[++i];
    };
    switch (arg) {
      case "--zcode-home": options.zcodeHome = value(); break;
      case "--out": options.out = value(); break;
      case "--archive": options.archive = value(); break;
      case "--map": options.map.push(value()); break;
      case "--metadata-only": options.metadataOnly = true; break;
      case "--include-automations": options.includeAutomations = true; break;
      case "--force": options.force = true; break;
      case "--apply": options.apply = true; break;
      case "--allow-running": options.allowRunning = true; break;
      case "--allow-unresolved": options.allowUnresolved = true; break;
      case "--allow-newer-source": options.allowNewerSource = true; break;
      case "--json": options.json = true; break;
      case "--port": options.port = value(); break;
      case "--no-open": options["no-open"] = true; break;
      default:
        if (arg.startsWith("-")) throw new UserError(`Unknown option ${arg}`);
        if (options.command) throw new UserError(`Unexpected argument ${arg}`);
        options.command = arg;
    }
  }
  return options;
}

async function printExport({ outDir, manifest, transferFile, readJson }) {
  const { projects, project_roots: roots, roots: rootInfo } = await readJson("projects.json");
  const { tasks } = await readJson("tasks.json");
  const taskCount = (projectId) => tasks.filter((task) => task.project_id === projectId).length;

  const lines = [
    `Export written to ${outDir}`,
    `  ZCode ${manifest.appVersion ?? "unknown"} on ${manifest.platform}, data root ${manifest.dataRoot}`,
    "",
    "Projects",
  ];
  // Every local project, so a user with several of them can see at a glance that all are in.
  const count = (n, noun) => `${n} ${noun}${n === 1 ? "" : "s"}`;
  for (const project of projects) {
    const folders = roots.filter((root) => root.project_id === project.project_id);
    lines.push(`  ${project.name}  (${count(folders.length, "folder")}, ${count(taskCount(project.project_id), "task")})`);
    for (const root of folders) {
      lines.push(`      ${root.root_path}${rootInfo?.[root.root_path]?.exists === false ? "   [missing on this computer]" : ""}`);
    }
  }
  const uncategorized = tasks.filter((task) => !task.project_id).length;
  if (uncategorized > 0) lines.push(`  (not in any project)  (${count(uncategorized, "task")})`);
  lines.push("");
  if (manifest.options.transcripts) {
    lines.push(
      `  ${tasks.length} tasks in total: ${count(manifest.counts.sessions, "session")}, ${count(manifest.counts.message, "message")}, ${count(manifest.counts.part, "part")}`,
    );
  } else {
    lines.push(`  ${tasks.length} tasks in total; conversations not included (--metadata-only)`);
  }
  if (manifest.counts.snapshots > 0) lines.push(`  ${manifest.counts.snapshots} imported-from-Claude snapshot file(s)`);
  if (manifest.options.automations) lines.push(`  ${manifest.counts.automations} automation(s)`);
  if (manifest.warnings.length > 0) lines.push("  Warnings:", ...manifest.warnings.map((warning) => `    - ${warning}`));
  lines.push(
    "The export contains every exported conversation and your folder paths, but no credentials.",
    `Next: move the ${transferFile ? "file" : "folder"} to the new computer, start and quit ZCode there once, then run`,
    `  zcode-migrate import --archive ${outDir} --map ${manifest.dataRoot}=<ZCode data root on the new computer>`,
  );
  process.stdout.write(`${lines.join("\n")}\n`);
}

function printImport(result) {
  const { plan, applied, backupDir, archive, stores } = result;
  const out = [];
  out.push(
    applied ? "ZCode import — applied" : plan.blocked ? "ZCode import — blocked, nothing was written" : "ZCode import — plan only, nothing was written",
    `  Export:  ${archive.root}  (ZCode ${plan.sourceVersion ?? "unknown"}, ${archive.manifest.createdAt})`,
    `  Target:  ${stores.dataRoot}  (ZCode ${plan.targetVersion ?? "unknown"})`,
    `  Backup:  ${backupDir ?? "none"}`,
    "",
    "Folder mappings",
  );
  if (plan.maps.length === 0) out.push("  (none; paths are kept as they were)");
  for (const entry of plan.maps) out.push(`  ${entry.from}  →  ${entry.to}   [${entry.reason}]`);
  out.push("");
  if (plan.unresolved.length > 0) {
    out.push("Folders that do not exist on this computer");
    for (const entry of plan.unresolved) {
      out.push(`  ✗ ${entry.label}`, `      ${entry.original}${entry.mapped !== entry.original ? `  →  ${entry.mapped}` : ""}`);
    }
    out.push("");
  }

  out.push(`Projects (${plan.projects.length})`);
  if (plan.projects.length === 0) out.push("  (none)");
  for (const project of plan.projects) {
    if (project.action === "merge") {
      out.push(`  merge   ${project.name}  (already here${project.addRoots.length ? `, +${project.addRoots.length} folder(s)` : ""})`);
    } else if (project.action === "repoint") {
      out.push(`  re-point ${project.name}  (already here; pointed at its folder, found now)`);
    } else {
      out.push(`  create  ${project.name}${project.renamed ? "  (renamed: name already in use)" : ""}`);
    }
    for (const root of project.roots) out.push(`            ${typeof root === "string" ? root : root.root_path}`);
  }
  out.push("");

  const inserted = plan.tasks.filter((task) => task.action === "insert");
  out.push(`Tasks (${plan.tasks.length})`);
  out.push(`  import  ${inserted.length}`);
  out.push(`  skip    ${plan.counts.tasksExisting} already on this computer, ${plan.counts.tasksPurged} permanently deleted on this computer`);
  if (plan.counts.tasksRepointed > 0) out.push(`  re-point ${plan.counts.tasksRepointed} already on this computer, pointed at their folders, found now`);
  for (const task of inserted) {
    const sessions = task.sessions.filter((session) => session.action === "insert");
    out.push(`    + ${task.title || task.taskId}`);
    if (sessions.length > 0) {
      const messages = sessions.reduce((n, session) => n + session.tables.filter((t) => t.table === "message").reduce((m, t) => m + t.rows.length, 0), 0);
      out.push(`        ${sessions.length} session(s), ${messages} message(s)  ${plan.placements.get(task.taskId).demote ? "[worktree task → ordinary task]" : ""}`.trimEnd());
    }
  }
  out.push("");

  if (plan.automations.length > 0) out.push(`Automations: ${plan.automations.length}, imported paused`, "");
  if (plan.groups.reduce((n, group) => n + group.rows.length, 0) > 0) {
    out.push(`Groups: ${plan.groups.reduce((n, group) => n + group.rows.length, 0)} row(s)`, "");
  }
  if (plan.passthroughColumns.length > 0) {
    out.push("Columns carried as-is (not interpreted by this tool)", `  ${plan.passthroughColumns.join(", ")}`, "");
  }
  for (const [table, columns] of Object.entries(plan.droppedColumns)) {
    out.push(`Columns dropped because this ZCode lacks them (${table})`, `  ${columns.join(", ")}`, "");
  }
  if (plan.warnings.length > 0) out.push("Warnings:", ...plan.warnings.map((warning) => `  - ${warning}`), "");

  if (result.noop) {
    out.push("Nothing to write: everything in this export is already on this computer. No backup was taken.");
  } else if (applied) {
    const repointed = plan.counts.tasksRepointed > 0 ? `, ${plan.counts.tasksRepointed} task(s) already here pointed at their folders` : "";
    out.push(`Done. ${plan.counts.tasksImported} task(s) imported${repointed}. To undo: quit ZCode and follow ${join(backupDir, "backup.json")}.`);
  } else if (plan.blocked) {
    out.push("Blocked: resolve the folders above with --map OLD=NEW, or pass --allow-unresolved to import with the old paths.");
  } else {
    out.push("Re-run with --apply to import. ZCode makes a backup of both databases first.");
  }
  process.stdout.write(`${out.join("\n")}\n`);
}

function printJson(value) {
  process.stdout.write(`${JSON.stringify(value, null, 2)}\n`);
}

main(process.argv.slice(2)).then(
  (code) => {
    process.exitCode = code;
  },
  (error) => {
    if (error instanceof UserError) {
      process.stderr.write(`zcode-migrate: ${error.message}\n${error.detail ? `${error.detail}\n` : ""}`);
      process.exitCode = 1;
    } else {
      process.stderr.write(`zcode-migrate: unexpected failure\n${error.stack ?? error}\n`);
      process.exitCode = 2;
    }
  },
);
