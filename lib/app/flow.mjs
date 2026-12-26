// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: 2026 Dan Park <dpark.sports@gmail.com>

import { mkdir, mkdtemp, readdir, rm, stat } from "node:fs/promises";
import { homedir, tmpdir } from "node:os";
import { dirname, join, normalize } from "node:path";
import { listBackups, restoreBackup } from "../backups.mjs";
import { UserError } from "../errors.mjs";
import { runExport } from "../export.mjs";
import { expandHome, runImport, tasksWithoutFolder } from "../import.mjs";
import { createPathMapper } from "../paths.mjs";
import { locateProjects } from "../project-locator.mjs";
import { locateStores } from "../stores.mjs";
import { suggestedTransferFileName, writeTransferFile } from "../transfer-file.mjs";
import { counted, plainWarnings } from "../warnings.mjs";

const WORK_PREFIX = "zcode-transfer-work-";
// A folder a crashed run left behind is removed by the next run, once it is surely not in use.
const ABANDONED_AFTER_MS = 24 * 60 * 60 * 1000;

/**
 * The flow behind ZCode Transfer's screens, on every system the page runs on: save
 * everything as one file on the old computer, look at what a file would change on
 * the new one, find the folders it needs, bring it over, and undo that. The same
 * flow as the Mac app's (`TransferModel` in the Swift package): it knows nothing of
 * a page, and reaches the computer only through the desktop it is given.
 *
 * The screens are not a method each: they read `snapshot()`, which is everything
 * the page shows, as plain data. What goes wrong becomes a problem in that
 * snapshot, in words, and never an exception: the page has one place to show it.
 */
export class TransferFlow {
  constructor(desktop, { workRoot = tmpdir(), home = homedir(), now = () => new Date(), log = console.error } = {}) {
    this.desktop = desktop;
    this.workRoot = workRoot;
    this.home = home;
    this.now = now;
    this.log = log;
    this.work = null;
    /** The transfer file being looked at, in the work folder, and the name the person knows it by. */
    this.file = null;
    this.fileName = null;
    /** What the open file says about its folders, read once per review for matching by git remote. */
    this.document = null;
    this.state = freshState();
  }

  // ---- What the page shows --------------------------------------------------------------------

  async snapshot() {
    return JSON.parse(
      JSON.stringify({
        platform: this.desktop.platform,
        dataRoot: this.desktop.dataRoot,
        home: this.home,
        zcodeIsSetUp: await this.zcodeIsSetUp(),
        problem: this.state.problem,
        activity: this.state.activity,
        save: { ...this.state.save, path: undefined },
        bringOver: {
          ...this.state.bringOver,
          maps: undefined,
          skipped: undefined,
          howChosen: undefined,
          backup: forScreen(this.state.bringOver.backup),
          missing: this.missing().length,
        },
        backups: this.state.backups.filter((backup) => backup.restoredAt === null).map(forScreen),
        undoNote: this.state.undoNote,
        withoutFolder: this.state.withoutFolder,
        zcodeRunning: this.state.zcodeRunning,
      }),
    );
  }

  async zcodeIsSetUp() {
    const stores = locateStores(this.desktop.dataRoot);
    return (await isFile(stores.tasksIndex)) && isFile(stores.cliDb);
  }

  /** Folders that still have to be found, or agreed to, before anything can be brought over. */
  missing() {
    const bring = this.state.bringOver;
    return [...bring.projects.flatMap((project) => project.folders), ...bring.looseFolders].filter((folder) => !folder.found && !folder.skipped);
  }

  // ---- Saving on the old computer -------------------------------------------------------------

  /** Reads what there is to save, so the page can show it before anything is written. */
  async readForSaving() {
    const save = this.state.save;
    this.state.problem = null;
    save.stage = "reading";
    save.summary = null;
    save.file = null;
    save.warnings = [];
    if (!(await this.zcodeIsSetUp())) {
      save.stage = "failed";
      this.state.problem = { title: "ZCode hasn’t been set up on this computer yet.", text: "Open ZCode once, then come back here." };
      return;
    }
    await this.busy("Reading your projects…", async () => {
      // Automations are always counted here: the person needs to see that there are some before
      // deciding whether they should travel.
      const out = await this.freshScratch("preview");
      try {
        const result = await runExport({ zcodeHome: this.desktop.dataRoot, out, includeAutomations: true });
        save.summary = await summarizeForScreen(result);
        save.warnings = plainWarnings(result.manifest.warnings);
        save.stage = "ready";
      } finally {
        // The copy has done its job once it has been looked at.
        await rm(out, { recursive: true, force: true });
      }
    });
    if (save.stage !== "ready") save.stage = "failed";
  }

  /** Saves everything as one transfer file in the work folder, ready for the page to hand to the browser. */
  async saveFile({ includeAutomations } = {}) {
    const save = this.state.save;
    if (save.stage !== "ready") return;
    this.state.problem = null;
    if (includeAutomations !== undefined) save.includeAutomations = Boolean(includeAutomations);
    await this.busy("Saving your transfer file…", async () => {
      // Taken at the last moment, so the file holds what ZCode knows right now.
      const out = await this.freshScratch("saving");
      const name = suggestedTransferFileName(this.now());
      const target = join(await this.scratch(), name);
      try {
        const result = await runExport({ zcodeHome: this.desktop.dataRoot, out, includeAutomations: save.includeAutomations });
        save.summary = await summarizeForScreen(result);
        await writeTransferFile(out, target);
      } finally {
        // The copy has done its job once the file is written, or has failed to be.
        await rm(out, { recursive: true, force: true });
      }
      save.file = { name, path: target, bytes: (await stat(target)).size };
      save.stage = "saved";
    });
  }

  // ---- Bringing over on the new computer ------------------------------------------------------

  /** Lists earlier imports on this computer, each of which can be undone, and what is here without its folder. */
  async refreshBackups() {
    this.state.backups = await listBackups(this.desktop.dataRoot);
    this.state.zcodeRunning = await this.desktop.isZCodeRunning();
    this.state.withoutFolder = await this.findWithoutFolder();
  }

  /** In counts for the screen; a lookup that fails is only a note gone, never a screen that will not show. */
  async findWithoutFolder() {
    try {
      const { taskCount, projectCount } = await tasksWithoutFolder(this.desktop.dataRoot);
      return { taskCount, projectCount };
    } catch (error) {
      this.log("ZCode Transfer: could not look for tasks without their folder:", error.message);
      return { taskCount: 0, projectCount: 0 };
    }
  }

  /**
   * Points what is already on this computer at its folders, found now, without a file from the old computer: this
   * computer's own file is saved and opened as one from the old computer would be. What is already here is then only
   * pointed at the folders, never imported twice.
   */
  async repairFolders() {
    this.state.problem = null;
    if (!(await this.zcodeIsSetUp())) {
      this.state.problem = {
        title: "ZCode hasn’t been set up on this computer yet.",
        text: "Open ZCode once and quit it, then point your tasks at their folders.",
      };
      return;
    }
    const name = suggestedTransferFileName(this.now());
    const target = join(await this.scratch(), name);
    const saved = await this.busy("Saving a file of what is on this computer…", async () => {
      await rm(target, { force: true });
      await runExport({ zcodeHome: this.desktop.dataRoot, out: target, includeAutomations: false });
    });
    if (!saved) return;
    // The file that was being looked at, if any, has done its job: this one takes its place.
    if (this.file) await rm(this.file, { force: true });
    await this.openTransferFile(target, name);
  }

  /** Opens a transfer file, wherever the page has put it. */
  async openTransferFile(path, name) {
    this.state.problem = null;
    if (!(await this.zcodeIsSetUp())) {
      this.state.bringOver = freshBringOver();
      this.state.problem = {
        title: "ZCode hasn’t been set up on this computer yet.",
        text: "Open ZCode once and quit it, then bring your file over.",
      };
      return;
    }
    this.file = path;
    this.fileName = name;
    const bring = freshBringOver();
    bring.stage = "reviewing";
    bring.fileName = name;
    this.state.bringOver = bring;
    await this.busy("Checking the transfer file…", () => this.review());
    if (bring.projects.length === 0 && bring.looseTaskCount === 0) bring.stage = "choosing";
  }

  /** Works out what the file would change here, without writing anything. */
  async review() {
    const bring = this.state.bringOver;
    const result = await runImport(this.importOptions(false));
    const projectsDoc = await result.archive.readJson("projects.json");
    const tasks = (await result.archive.readJson("tasks.json")).tasks ?? [];
    const mapper = createPathMapper(result.plan.maps);
    const rootRows = [...(projectsDoc.project_roots ?? [])].sort((a, b) => a.position - b.position);
    const exists = createExistsCache();

    const folder = async (old, mapped, taskTitle = null, primary = false) => {
      const skipped = bring.skipped.includes(mapped);
      const found = await exists(mapped);
      let how = null;
      if (!skipped && found) {
        const rule = mapper.ruleFor(old);
        if (bring.howChosen[old]) how = bring.howChosen[old];
        else if (rule && rule.reason !== "--map") how = rule.reason === "data root" ? "inside ZCode’s own folder" : rule.reason;
        else if (mapped === old) how = "same place as before";
      }
      return { original: old, mapped, found, how, skipped, taskTitle, primary };
    };

    const projectsInFile = projectsDoc.projects ?? [];
    const foldersOfProject = [];
    for (const project of projectsInFile) {
      const rows = rootRows.filter((row) => row.project_id === project.project_id);
      const namesPrimary = rows.some((row) => Number(row.is_primary) === 1);
      foldersOfProject.push({
        id: project.project_id,
        // ZCode's rule: a new task needs the project's main folder. The first folder stands in when none is marked.
        folders: await Promise.all(rows.map((row, at) => folder(row.root_path, mapper(row.root_path), null, Number(row.is_primary) === 1 || (!namesPrimary && at === 0)))),
      });
    }

    // A task's own folder, when it is not its project's: ZCode needs each of them. It is listed
    // when it is missing, or when it is somewhere else on this computer than it was on the old one.
    // A task that belongs to no project is listed apart from every project.
    const titleOf = new Map(tasks.map((task) => [task.task_id, task.title ?? ""]));
    const projectOf = new Map(tasks.map((task) => [task.task_id, task.project_id ?? null]));
    const workspaceOf = new Map(tasks.map((task) => [task.task_id, task.workspace_path ?? ""]));
    const listed = new Set(foldersOfProject.flatMap((entry) => entry.folders.map((one) => one.mapped)));
    const taskFolders = new Map();
    const listTaskFolder = async (old, mapped, taskId) => {
      if (!taskId || !mapped || listed.has(mapped) || (mapped === old && (await exists(mapped)))) return;
      listed.add(mapped);
      const project = projectOf.get(taskId) ?? null;
      if (!taskFolders.has(project)) taskFolders.set(project, []);
      taskFolders.get(project).push(await folder(old, mapped, titleOf.get(taskId)));
    };
    // The plan lists projects in the order the file does, so the two line up.
    const planned = result.plan.projects;
    for (const task of result.plan.tasks) {
      if (task.action === "insert") {
        await listTaskFolder(workspaceOf.get(task.taskId), task.row.workspace_path, task.taskId);
        // A session of a task can have a folder of its own.
        for (const session of task.sessions ?? []) {
          if (session.action === "insert") await listTaskFolder(session.row.directory, session.row.directory, task.taskId);
        }
      } else if (task.action === "repoint") {
        // A task already here, pointed at its folder now.
        await listTaskFolder(workspaceOf.get(task.taskId), task.changes.workspace_path ?? mapper(workspaceOf.get(task.taskId)), task.taskId);
      }
    }

    bring.projects = projectsInFile
      .filter((project) => project.project_id)
      .map((project, index) => {
        const plan = planned[index] ?? {};
        return {
          id: project.project_id,
          name: project.name ?? project.project_id,
          taskCount: tasks.filter((task) => task.project_id === project.project_id).length,
          joinsExisting: plan.action === "merge" ? plan.name : null,
          arrivesAs: plan.action === "create" && plan.renamed ? plan.name : null,
          // Already on this computer without a folder, and now pointed at the one that is found.
          pointed: plan.action === "repoint" && plan.moves.length > 0,
          folders: [...(foldersOfProject.find((entry) => entry.id === project.project_id)?.folders ?? []), ...(taskFolders.get(project.project_id) ?? [])],
        };
      });
    bring.savedAt = Date.parse(result.archive.manifest.createdAt) || null;
    bring.sourceVersion = result.plan.sourceVersion ?? null;
    bring.withoutConversations = result.archive.listFiles("sessions/").length === 0;
    bring.looseTaskCount = tasks.filter((task) => !task.project_id).length;
    bring.looseFolders = taskFolders.get(null) ?? [];
    bring.alreadyHere = result.plan.counts.tasksExisting;
    bring.deletedHere = result.plan.counts.tasksPurged;
    bring.pointedNow = result.plan.counts.tasksRepointed;
    // ZCode starts no new task in a project whose main folder is not on this computer.
    bring.noFolderHere = bring.projects.filter((project) => project.folders.some((one) => one.primary && !one.found)).length;
    bring.automations = result.plan.automations.filter((automation) => automation.action === "insert").length;
    bring.nothingToDo = result.plan.writes === 0;
    bring.warnings = plainWarnings(result.plan.warnings);
    this.document = projectsDoc;
    this.state.zcodeRunning = await this.desktop.isZCodeRunning();
  }

  importOptions(apply) {
    const bring = this.state.bringOver;
    return {
      archive: this.file,
      archiveName: this.fileName,
      zcodeHome: this.desktop.dataRoot,
      map: bring.maps,
      apply,
      allowRunning: !apply,
      allowedUnresolved: bring.skipped,
      runningMarkers: this.desktop.runningMarkers,
      runningProbes: this.desktop.runningProbes,
    };
  }

  /** The person points at one folder for one exported folder: chosen with the system's dialog, or typed. */
  async chooseFolder(old, chosen) {
    if (typeof old !== "string" || typeof chosen !== "string" || chosen.trim() === "") return;
    const path = typedPath(chosen, this.home);
    if (!(await isDirectory(path))) throw new UserError(`There is no folder at ${displayPath(path, this.home)}.`);
    this.point(old, path, "you chose it");
    await this.replan();
  }

  /** Searches a folder for every missing project folder at once. */
  async lookForFolders(root) {
    if (!this.file) return;
    const bring = this.state.bringOver;
    this.state.problem = null;
    root = typedPath(root, this.home);
    await this.busy("Looking for your projects…", async () => {
      const wanted = await Promise.all(
        this.missing().map(async (folder) => ({ path: folder.original, remote: this.document?.roots?.[folder.original]?.gitRemote ?? null })),
      );
      const { matches, foldersSearched } = await locateProjects(wanted, { root });
      for (const [old, match] of matches) this.point(old, match.folder, match.how);
      if (matches.size === 0) {
        bring.searchNote = `None of the ${counted(wanted.length, "missing folder")} turned up among the ${counted(foldersSearched, "folder")} in ${displayPath(root, this.home)}.`;
      } else {
        bring.searchNote = `Found ${counted(matches.size, "of the missing folder")} in ${displayPath(root, this.home)} by looking at ${counted(foldersSearched, "folder")}.`;
      }
      await this.review();
    });
  }

  /** Brings the tasks over with this folder missing, keeping the path it had. */
  async skip(mapped) {
    if (!this.file) return;
    const bring = this.state.bringOver;
    if (!bring.skipped.includes(mapped)) bring.skipped.push(mapped);
    await this.replan();
  }

  /** Goes ahead without every folder that could not be found. */
  async skipAllMissing() {
    if (!this.file) return;
    const bring = this.state.bringOver;
    for (const folder of this.missing()) bring.skipped.push(folder.mapped);
    await this.replan();
  }

  async unskip(mapped) {
    if (!this.file) return;
    const bring = this.state.bringOver;
    bring.skipped = bring.skipped.filter((path) => path !== mapped);
    await this.replan();
  }

  point(old, chosen, how) {
    const bring = this.state.bringOver;
    bring.maps = bring.maps.filter((entry) => !entry.startsWith(`${old}=`));
    bring.maps.push(`${old}=${chosen}`);
    bring.skipped = bring.skipped.filter((path) => path !== chosen);
    bring.howChosen[old] = how;
  }

  async replan() {
    this.state.problem = null;
    await this.busy("Checking the transfer file…", () => this.review());
  }

  /** Writes everything into ZCode. ZCode must not be running: the page asks for it to be quit. */
  async bringOver() {
    const bring = this.state.bringOver;
    this.state.problem = null;
    if (!this.file) return;
    if (bring.nothingToDo) {
      // Nothing will be written, so ZCode stays open and nothing is run.
      bring.stage = "done";
      return;
    }
    if (this.missing().length > 0) return;
    if (await this.desktop.isZCodeRunning()) {
      this.state.zcodeRunning = true;
      this.state.problem = { title: "ZCode is still open.", text: "Quit ZCode yourself, then try again. Nothing has been changed." };
      return;
    }
    this.state.zcodeRunning = false;
    await this.busy("Bringing everything over…", async () => {
      const result = await runImport(this.importOptions(true));
      if (!result.applied) {
        // The engine holds back, rather than writes half a plan, when a folder that was there a
        // moment ago is gone. Show the list as it is now.
        bring.stage = "reviewing";
        await this.review();
        this.state.problem = { title: "Nothing was brought over.", text: "A folder went missing since this file was checked. Look at the list, then try again." };
        return;
      }
      bring.resultTasks = result.plan.counts.tasksImported;
      bring.resultProjects = result.plan.counts.projectsCreated + result.plan.counts.projectsMerged;
      bring.resultPointed = result.plan.counts.tasksRepointed;
      bring.backup = result.backupDir ? ((await listBackups(this.desktop.dataRoot)).find((backup) => backup.dir === result.backupDir) ?? null) : null;
      bring.nothingToDo = Boolean(result.noop);
    });
    if (this.state.problem) return;
    bring.stage = "done";
    await this.refreshBackups();
  }

  /** Puts ZCode back as it was right before an import. */
  async undo(backupId) {
    const backup = this.state.backups.find((entry) => entry.id === backupId);
    this.state.problem = null;
    if (!backup) return;
    if (await this.desktop.isZCodeRunning()) {
      this.state.zcodeRunning = true;
      this.state.problem = { title: "ZCode is still open.", text: "Quit ZCode yourself, then try again. Nothing has been changed." };
      return;
    }
    this.state.zcodeRunning = false;
    await this.busy("Putting ZCode back as it was…", () => restoreBackup(this.desktop.dataRoot, backup));
    if (this.state.problem) return;
    await this.startAnotherFile();
    await this.refreshBackups();
    this.state.undoNote = `Undone. ZCode is back to how it was before the import at ${when(backup.createdAt)}.`;
  }

  /** Back to the first screen. Nothing is kept of the file that was saved, or of the one being looked at. */
  async goHome() {
    const saved = this.state.save.file?.path;
    await this.startAnotherFile();
    // The copy has done its job once the person leaves: the browser has the file by now.
    if (saved) await rm(saved, { force: true });
    this.state.save = freshSave();
  }

  /** Back to the drop zone, ready for the next file. */
  async startAnotherFile() {
    this.state.problem = null;
    const { backups, undoNote, withoutFolder } = this.state;
    this.state = { ...freshState(), backups, undoNote, withoutFolder };
    // The copy of the file the page handed over has done its job.
    if (this.file) await rm(this.file, { force: true });
    this.file = null;
    this.fileName = null;
    this.document = null;
  }

  dismissProblem() {
    this.state.problem = null;
  }

  // ---- Work folder ----------------------------------------------------------------------------

  /** A private folder for what is being worked on. Between steps it is empty, and it goes away
   * with `discard()`: what passes through it is a copy of the person's data. */
  async scratch() {
    if (!this.work) {
      await mkdir(this.workRoot, { recursive: true });
      this.work = await mkdtemp(join(this.workRoot, WORK_PREFIX));
    }
    return this.work;
  }

  async freshScratch(name) {
    const path = join(await this.scratch(), name);
    await rm(path, { recursive: true, force: true });
    return path;
  }

  /** Removes the work folder now, with anything left in it. The server calls this when it stops. */
  async discard() {
    if (!this.work) return;
    await rm(this.work, { recursive: true, force: true });
    this.work = null;
  }

  /** Removes work folders an earlier run left behind because it could not end cleanly. */
  static async removeAbandonedWorkFolders(workRoot = tmpdir(), now = Date.now()) {
    for (const name of await readdir(workRoot).catch(() => [])) {
      if (!name.startsWith(WORK_PREFIX)) continue;
      const path = join(workRoot, name);
      const info = await stat(path).catch(() => null);
      if (info && now - info.mtimeMs > ABANDONED_AFTER_MS) await rm(path, { recursive: true, force: true });
    }
  }

  /** Runs one step with something to show while it goes, and keeps what goes wrong as a problem. */
  async busy(text, body) {
    this.state.activity = text;
    try {
      await body();
      return true;
    } catch (error) {
      this.state.problem = problemOf(error, this.log);
      return false;
    } finally {
      this.state.activity = null;
    }
  }
}

/** A backup as the screens say where it is: the folder that holds it is short enough to read whole. */
function forScreen(backup) {
  return backup ? { ...backup, parent: dirname(backup.dir) } : null;
}

function freshState() {
  return {
    problem: null,
    activity: null,
    save: freshSave(),
    bringOver: freshBringOver(),
    backups: [],
    undoNote: null,
    zcodeRunning: false,
    // Tasks already on this computer whose folder is not here, in counts.
    withoutFolder: { taskCount: 0, projectCount: 0 },
  };
}

function freshSave() {
  // Automations travel too. They arrive switched off.
  return { stage: "idle", summary: null, includeAutomations: true, file: null, warnings: [] };
}

function freshBringOver() {
  return {
    stage: "choosing",
    fileName: null,
    savedAt: null,
    sourceVersion: null,
    projects: [],
    // Folders of tasks that belong to no project.
    looseFolders: [],
    looseTaskCount: 0,
    withoutConversations: false,
    alreadyHere: 0,
    deletedHere: 0,
    // Tasks already on this computer that this import points at their folders, found now.
    pointedNow: 0,
    // Projects whose main folder is not on this computer: ZCode starts no new task in them until it is.
    noFolderHere: 0,
    automations: 0,
    // Nothing in the file is new to this computer.
    nothingToDo: false,
    searchNote: null,
    resultTasks: 0,
    resultProjects: 0,
    resultPointed: 0,
    backup: null,
    warnings: [],
    // Folder mappings the person chose, each `OLD=NEW`, and the ones agreed to be left missing.
    maps: [],
    skipped: [],
    howChosen: {},
  };
}

/** What the save screen shows, read back from what the export wrote. */
async function summarizeForScreen(result) {
  const { projects, project_roots: roots, roots: info } = await result.readJson("projects.json");
  const { tasks } = await result.readJson("tasks.json");
  const conversations = Boolean(result.manifest.options?.transcripts);
  return {
    projects: projects.map((project) => ({
      id: project.project_id,
      name: project.name ?? project.project_id,
      taskCount: tasks.filter((task) => task.project_id === project.project_id).length,
      folders: roots
        .filter((root) => root.project_id === project.project_id)
        .map((root) => ({ path: root.root_path, missing: info?.[root.root_path]?.exists === false })),
    })),
    uncategorizedTasks: tasks.filter((task) => !task.project_id).length,
    totalTasks: tasks.length,
    messages: conversations ? result.manifest.counts.message : null,
    automations: result.manifest.counts.automations,
  };
}

function problemOf(error, log) {
  if (error instanceof UserError) {
    // The engine's messages are complete sentences with a plain-language explanation.
    return { title: "That didn’t work.", text: error.detail ? `${error.message}\n${error.detail}` : error.message };
  }
  log(error.stack ?? error);
  return { title: "Something went wrong.", text: error?.message ?? String(error) };
}

function createExistsCache() {
  const cache = new Map();
  return (path) => {
    if (typeof path !== "string" || path === "") return Promise.resolve(false);
    if (!cache.has(path)) cache.set(path, stat(path).then((info) => info.isDirectory(), () => false));
    return cache.get(path);
  };
}

function isFile(path) {
  return stat(path).then(
    (info) => info.isFile(),
    () => false,
  );
}

function isDirectory(path) {
  return stat(path).then(
    (info) => info.isDirectory(),
    () => false,
  );
}

/** A path as somebody typed it: `~` for their home folder, and the slashes this system writes paths with. */
function typedPath(path, home) {
  return normalize(expandHome(path.trim(), home));
}

/** A path the way people write it: the home folder shown as `~`. */
export function displayPath(path, home = homedir()) {
  return path === home || path.startsWith(`${home}/`) || path.startsWith(`${home}\\`) ? `~${path.slice(home.length)}` : path;
}

function when(millis) {
  return new Intl.DateTimeFormat(undefined, { dateStyle: "medium", timeStyle: "short" }).format(new Date(millis));
}

