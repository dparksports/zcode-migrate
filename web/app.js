"use strict";

// ZCode Transfer's page: the Mac app's screens, drawn by the browser on Windows, Ubuntu, and
// anywhere else there is no app of its own. It decides nothing about ZCode's data: every step
// is the app's (lib/app/server.mjs), reached with a token that only this tab holds. It has no
// build step, and loads nothing from anywhere but the app.

(() => {
  const TOKEN_KEY = "zcode-transfer-token";
  // Work that takes longer than this gets something to look at while it goes.
  const OVERLAY_AFTER_MS = 150;
  const SVG = "http://www.w3.org/2000/svg";

  // ---- The app behind the page -----------------------------------------------------------------

  let token = takeToken();
  let state = null;
  /** The app is gone: this tab was closed and came back, or the app was stopped. */
  let disconnected = token === null;
  let wasConnected = false;
  /** A problem the page found itself, shown where the app's are. */
  let refusal = null;
  /**
   * The step the app is doing: what to say while it goes (`label`), whether to cover the window
   * (`modal`), and, when it waits for the person in a dialog of the system's own, what to say
   * instead (`note`) and where (`noteFor`).
   */
  let pending = null;
  let overlayTimer = null;

  /** The token from the address this tab was opened with, kept for this tab only. */
  function takeToken() {
    const inAddress = location.hash.slice(1);
    if (!/^[0-9a-f]{48}$/.test(inAddress)) return sessionStorage.getItem(TOKEN_KEY);
    // Taken out of the address at once, so that it is in no history and on no screen but this one.
    try {
      sessionStorage.setItem(TOKEN_KEY, inAddress);
      history.replaceState(null, "", location.pathname + location.search);
    } catch {
      return inAddress;
    }
    return inAddress;
  }

  class Gone extends Error {}
  class Refused extends Error {}

  /** Asks the app for something. Answers with what the app sends, or throws `Refused` in its words. */
  async function send(method, path, body, answerIsJson = true) {
    const json = typeof body === "object" && body !== null && !(body instanceof Blob);
    let response;
    try {
      response = await fetch(path, {
        method,
        headers: { Authorization: `Bearer ${token}`, ...(json ? { "Content-Type": "application/json" } : {}) },
        body: method === "GET" ? undefined : json ? JSON.stringify(body) : body,
      });
    } catch {
      throw new Gone();
    }
    const type = response.headers.get("content-type") ?? "";
    const answer = type.includes("json") ? await response.json() : answerIsJson ? null : await response.blob();
    if (!response.ok) throw new Refused(answer?.problem?.text ?? `The app could not do that (${response.status}).`);
    return answer;
  }

  /** Asks the app for a step, then shows the screens as they stand afterwards. */
  async function step(method, path, body = {}) {
    const answer = await send(method, path, body);
    if (answer.state) {
      state = answer.state;
      wasConnected = true;
    }
    return answer;
  }

  /**
   * Runs one step with something to show while it goes, and keeps what goes wrong as a problem.
   * Only one step runs at a time: every button waits until this one is over.
   */
  async function act(label, work, { modal = true, note = "", noteFor = null } = {}) {
    if (pending) return;
    refusal = null;
    pending = { label, modal, note, noteFor, since: Date.now() };
    overlayTimer = setTimeout(render, OVERLAY_AFTER_MS);
    render();
    try {
      await work();
    } catch (error) {
      if (error instanceof Refused) refusal = error.message;
      else if (!(error instanceof Gone)) throw error;
    } finally {
      clearTimeout(overlayTimer);
      overlayTimer = null;
      pending = null;
      render();
    }
  }

  // ---- What is on screen -----------------------------------------------------------------------

  const windowElement = document.getElementById("window");
  /** welcome | save | bringOver. Everything else is the app's; this is the one thing only the page knows. */
  let screen = "welcome";
  let screenChanged = false;
  /** A path being typed in, where the system has no folder chooser of its own. */
  let typing = null;
  let zcodeOpened = false;
  let downloaded = false;

  /** Shows another screen: from the top, and read out from its title. */
  function show(next) {
    screen = next;
    screenChanged = true;
    render();
  }

  function render() {
    const focused = document.activeElement?.dataset?.key ?? null;
    const scrollTop = window.scrollY;
    windowElement.replaceChildren(...(state ? screenTree() : [token ? waiting() : gone()]));
    windowElement.setAttribute("aria-busy", String(pending !== null));
    if (focused) document.querySelector(`[data-key="${CSS.escape(focused)}"]`)?.focus({ preventScroll: true });
    if (screenChanged) {
      screenChanged = false;
      requestAnimationFrame(() => {
        window.scrollTo(0, 0);
        windowElement.querySelector("h1.title")?.focus({ preventScroll: true });
      });
    } else {
      requestAnimationFrame(() => window.scrollTo(0, scrollTop));
    }
  }

  function screenTree() {
    const problem = refusal ? { title: "That didn’t work.", text: refusal } : state.problem;
    const sheet = h("div", { class: "sheet" },
      problem ? problemBanner(problem) : null,
      content(),
      screen === "welcome" ? null : bottomBar());
    const covering = pending?.modal && Date.now() - pending.since >= OVERLAY_AFTER_MS;
    sheet.inert = Boolean(covering);
    return covering ? [sheet, workingOverlay(pending.label)] : [sheet];
  }

  function waiting() {
    return h("main", { class: "content centred" }, h("h1", { class: "title" }, "ZCode Transfer"));
  }

  function content() {
    if (disconnected) return gone();
    if (screen === "save") return saveScreen();
    if (screen === "bringOver") return bringOverScreen();
    return welcomeScreen();
  }

  function gone() {
    return h("main", { class: "content centred" },
      h("section", { class: "result" },
        icon("warning", { size: 54, extra: "result-icon orange" }),
        h("h1", { class: "title", tabindex: "-1" }, wasConnected ? "ZCode Transfer has stopped" : "This page isn’t connected to ZCode Transfer"),
        h("p", { class: "callout secondary" }, "Close this tab. To move anything, start ZCode Transfer again and use the page it opens.")));
  }

  // ---- The first screen ------------------------------------------------------------------------

  function welcomeScreen() {
    const mac = state.platform === "darwin";
    return h("main", { class: "content" },
      h("section", { class: "welcome" },
        h("div", { class: "welcome-group" },
          h("div", { class: "emblem", "aria-hidden": "true" }, emblem()),
          h("div", { class: "welcome-title" },
            h("h1", { class: "title", tabindex: "-1" }, "Move ZCode to another computer"),
            h("p", { class: "callout secondary" }, "Takes your projects, their tasks and conversations from one computer to another.")),
          h("div", { class: "steps" },
            stepItem(1, "Save on your old computer", "One file holds the projects, tasks and conversations on that computer."),
            stepItem(2, "Move the file", mac ? "AirDrop it, or use a USB stick or a shared disk." : "Use a USB stick or a shared disk."),
            stepItem(3, "Open it on your new computer", "ZCode Transfer puts everything in place.")),
          h("div", { class: "question" },
            h("h2", { class: "headline" }, "Which computer is this?"),
            h("div", { class: "choices" },
              choice("upload", "Save a transfer file", "This is my old computer.", "save-file", startSaving),
              choice("download", "Bring over from a file", "This is my new computer.", "bring-over", startBringingOver)))),
        h("div", { class: "welcome-promise" }, note("lock", "Passwords and tokens never leave this computer."))));
  }

  function stepItem(number, title, text) {
    return h("div", { class: "step" },
      h("div", { class: "step-number", "aria-hidden": "true" }, String(number)),
      h("h3", { class: "headline" }, title),
      h("p", { class: "secondary" }, text));
  }

  /** One of the two ways to start: a button as wide as the space it shares with the other. */
  function choice(symbol, title, text, key, action) {
    return h("div", { class: "choice" },
      button(title, action, { key }, icon(symbol)),
      h("p", { class: "caption secondary" }, text));
  }

  function startSaving() {
    act("Reading your projects…", async () => {
      await step("POST", "/api/save/read");
      show("save");
    });
  }

  function startBringingOver() {
    act("", async () => {
      await step("POST", "/api/refresh");
      show("bringOver");
    });
  }

  // ---- Saving on the old computer --------------------------------------------------------------

  function saveScreen() {
    const save = state.save;
    if (save.stage === "saved") return h("main", { class: "content centred" }, savedResult(save));
    return h("main", { class: "content" },
      header("Save a transfer file", "Your projects, tasks and conversations on this computer go into one file. Nothing is removed from here."),
      ...(save.summary ? summary(save.summary) : []),
      save.stage === "failed" ? button("Try Again", startSaving) : null);
  }

  function summary(what) {
    const missing = new Set(what.projects.flatMap((project) => project.folders.filter((folder) => folder.missing).map((folder) => folder.path)));
    return [
      h("div", { class: "card totals" },
        stat(what.projects.length, "Projects"),
        stat(what.totalTasks, "Tasks"),
        what.messages !== null ? stat(what.messages, "Messages") : null),
      what.projects.length > 0
        ? h("div", { class: "card projects" }, ...what.projects.flatMap((project, index) => [
          index > 0 ? h("div", { class: "hairline" }) : null,
          h("div", { class: "project" },
            icon("folder", { extra: "text-accent" }),
            h("div", { class: "project-body" },
              h("div", { class: "project-name" },
                h("span", { class: "headline" }, project.name),
                h("span", { class: "callout secondary project-tasks" }, counted(project.taskCount, "task"))),
              ...project.folders.map((folder) => h("div", { class: "folder" },
                missing.has(folder.path) ? icon("warning", { extra: "orange" }) : null,
                pathText(folder.path, false),
                missing.has(folder.path) ? h("span", { class: "footnote orange" }, "is missing on this computer") : null)))),
        ]))
        : null,
      what.uncategorizedTasks > 0
        ? note("tray", `${counted(what.uncategorizedTasks, "task")} that ${what.uncategorizedTasks === 1 ? "is" : "are"} not in any project ${what.uncategorizedTasks === 1 ? "goes" : "go"} in the file too.`)
        : null,
      what.automations > 0
        ? h("div", { class: "header" },
          h("label", { class: "toggle" },
            h("input", {
              type: "checkbox",
              checked: state.save.includeAutomations,
              dataset: { key: "automations" },
              onchange: (event) => {
                // Shown at once; it goes to the app with the saving.
                state.save.includeAutomations = event.target.checked;
                render();
              },
            }),
            "Include scheduled automations"),
          h("p", { class: "callout secondary" }, "They arrive switched off, so nothing runs until you turn each one on."))
        : null,
      note("lock", "The file holds your conversations and the places of your folders. Passwords and tokens stay on this computer."),
      state.save.warnings.length > 0 ? warnings(state.save.warnings) : null,
    ];
  }

  function stat(number, label) {
    return h("div", { class: "stat", role: "img", "aria-label": `${number} ${label}` },
      h("span", { class: "stat-number", "aria-hidden": "true" }, String(number)),
      h("span", { class: "caption secondary", "aria-hidden": "true" }, label));
  }

  function saveFile() {
    act("Saving your transfer file…", async () => {
      await step("POST", "/api/save", { includeAutomations: state.save.includeAutomations });
      if (state.save.stage === "saved") await handFileOver();
    });
  }

  function savedResult(save) {
    const { file, summary: what } = save;
    return h("section", { class: "result" },
      icon("checkCircle", { size: 54, extra: "result-icon green" }),
      h("h1", { class: "title", tabindex: "-1" }, "Your transfer file is saved"),
      file
        ? [
          h("p", { class: "result-name selectable" }, file.name),
          h("p", { class: "callout secondary" }, [byteCount(file.bytes), counted(what?.totalTasks ?? 0, "task"), counted(what?.projects.length ?? 0, "project")].join(" · ")),
          h("div", { class: "result-actions" }, button(downloaded ? "Download Again" : "Download", downloadAgain, { key: "download" })),
          h("p", { class: "callout secondary" }, "Your browser saves the file as a download. Move it to your new computer, and open it there with ZCode Transfer."),
        ]
        : null);
  }

  function downloadAgain() {
    act("Handing the file to your browser…", handFileOver);
  }

  /** Hands the saved file to the browser, which saves it as a download: the one way out of a page. */
  async function handFileOver() {
    const blob = await send("GET", "/api/transfer-file", undefined, false);
    const url = URL.createObjectURL(blob);
    const link = h("a", { href: url, download: state.save.file.name });
    document.body.append(link);
    link.click();
    link.remove();
    setTimeout(() => URL.revokeObjectURL(url), 60_000);
    downloaded = true;
  }

  // ---- Bringing over on the new computer -------------------------------------------------------

  function bringOverScreen() {
    const flow = state.bringOver;
    if (flow.stage === "choosing") {
      return h("main", { class: "content" },
        header("Bring over from a transfer file", "Your projects, tasks and conversations appear in ZCode on this computer."),
        dropZone(),
        h("div", { class: "choose-file" },
          button("Choose Transfer File…", chooseFile, { primary: true, key: "choose-file" }),
          h("span", { class: "callout secondary" }, "or drop the file anywhere on this page.")),
        state.withoutFolder?.taskCount > 0 ? withoutFolderCard(state.withoutFolder) : null,
        state.undoNote ? note("checkCircle", state.undoNote, "green") : null,
        state.backups.length > 0 ? earlierImports(state.backups) : null);
    }
    // A result is short, and better looking in the middle.
    const result = flow.stage === "done" || flow.nothingToDo;
    return h("main", { class: result ? "content centred" : "content" }, ...review(flow));
  }

  /** Tasks already on this computer whose folder is not here: what that means, and the way out. */
  function withoutFolderCard(counts) {
    const one = counts.taskCount === 1;
    return h("div", { class: "missing", role: "status" },
      h("div", { class: "missing-text" },
        icon("warning", { extra: "orange" }),
        h("div", { class: "missing-text-body" },
          h("h2", { class: "headline" }, `${counted(counts.taskCount, "task")} on this computer ${one ? "is" : "are"} without ${one ? "its folder" : "their folders"}`),
          h("p", { class: "callout secondary" }, `ZCode cannot run commands in ${one ? "it" : "them"} until ${one ? "its folder is" : "their folders are"} here. No file from the old computer is needed: a file of what is on this computer is saved and opened, and ${one ? "its folder" : "their folders"} found or chosen.`))),
      h("div", { class: "missing-actions" },
        button(one ? "Point It at Its Folder…" : "Point Them at Their Folders…", repairFolders, { key: "repair-folders" })));
  }

  function repairFolders() {
    act("Saving a file of what is on this computer…", () => step("POST", "/api/repair"));
  }

  function dropZone() {
    return h("button", { type: "button", class: "dropzone", dataset: { key: "dropzone" }, onclick: chooseFile, "aria-label": "Transfer file" },
      icon("download", { size: 30 }),
      h("span", { class: "headline" }, "Drag a transfer file here"),
      h("span", { class: "callout secondary" }, "It ends in .zcodetransfer"));
  }

  function earlierImports(backups) {
    return h("div", { class: "earlier" },
      h("h2", { class: "headline" }, "Brought over earlier"),
      h("div", { class: "card" }, ...backups.slice(0, 3).flatMap((backup, index) => [
        index > 0 ? h("div", { class: "hairline" }) : null,
        h("div", { class: "earlier-row" },
          icon("history", { extra: "secondary" }),
          h("div", { class: "earlier-body" },
            h("span", { class: "callout" }, when(backup.createdAt, { month: "short", day: "numeric", hour: "numeric", minute: "2-digit" })),
            pathText(backup.exportPath ? fileName(backup.exportPath) : "From a transfer file", false)),
          button("Undo…", () => askUndo(backup), { danger: true, key: `undo-${backup.id}`, title: "Puts ZCode back as it was before this import" })),
      ])));
  }

  function openFile(file) {
    act("Checking the transfer file…", async () => {
      // The file as the browser read it, handed over whole.
      state = (await send("POST", `/api/open?name=${encodeURIComponent(file.name)}`, file)).state;
    });
  }

  let fileInput = null;
  function chooseFile() {
    fileInput ??= h("input", {
      type: "file",
      accept: ".zcodetransfer",
      hidden: true,
      onchange: () => {
        const file = fileInput.files[0];
        fileInput.value = "";
        if (file) openFile(file);
      },
    });
    document.body.append(fileInput);
    fileInput.click();
  }

  /** The drop zone takes a file only while it is on screen, and nothing else is going on. */
  function droppable() {
    return Boolean(state) && !disconnected && screen === "bringOver" && state.bringOver.stage === "choosing" && pending === null;
  }

  const carriesFiles = (event) => Array.from(event.dataTransfer?.types ?? []).includes("Files");
  const dropZoneOnScreen = () => windowElement.querySelector(".dropzone");
  // A file dropped on a page would otherwise open in this tab, and the app would be left behind.
  document.addEventListener("dragover", (event) => {
    if (!carriesFiles(event)) return;
    event.preventDefault();
    if (droppable()) dropZoneOnScreen()?.classList.add("targeted");
  });
  document.addEventListener("dragleave", (event) => {
    if (event.relatedTarget === null) dropZoneOnScreen()?.classList.remove("targeted");
  });
  document.addEventListener("drop", (event) => {
    if (!carriesFiles(event)) return;
    event.preventDefault();
    dropZoneOnScreen()?.classList.remove("targeted");
    const file = event.dataTransfer.files[0];
    if (file && droppable()) openFile(file);
  });

  function review(flow) {
    if (flow.stage === "done") {
      // Nothing was written, because nothing needed to be.
      if (flow.nothingToDo) {
        return [
          h("h1", { class: "title", tabindex: "-1" }, "Everything is already on this computer"),
          h("p", { class: "callout secondary" }, "ZCode already has every task in this file."),
          // Said here too: a project of the file may still be without its folder.
          flow.noFolderHere > 0 ? note("warning", withoutFolder(flow.noFolderHere, true), "orange") : null,
        ];
      }
      return [doneResult(flow)];
    }

    const taskCount = flow.projects.reduce((total, project) => total + project.taskCount, 0) + flow.looseTaskCount;
    const about = [];
    if (flow.savedAt) about.push(`Saved ${when(flow.savedAt)}`);
    about.push(counted(flow.projects.length, "project"), counted(taskCount, "task"));
    if (flow.sourceVersion) about.push(`ZCode ${flow.sourceVersion}`);
    const shown = [header(flow.nothingToDo ? "Everything in this file is already here" : "Bring these over?", about.join(" · "))];

    if (flow.nothingToDo) {
      // Nothing will be written, so where the folders are does not matter.
      shown.push(note("checkCircle", "ZCode on this computer already has every task in this file, so there is nothing to change.", "green"));
      if (flow.noFolderHere > 0) shown.push(note("warning", withoutFolder(flow.noFolderHere, true), "orange"));
    } else {
      const missing = everyFolder(flow).filter((folder) => !folder.found && !folder.skipped);
      if (missing.length > 0) shown.push(missingBanner(missing, flow.searchNote));
      if (flow.projects.length > 0) {
        shown.push(h("div", { class: "card projects" }, ...flow.projects.flatMap((project, index) => [
          index > 0 ? h("div", { class: "hairline" }) : null,
          projectRow(project),
        ])));
      }
      if (flow.looseTaskCount > 0) shown.push(looseTasks(flow));
      const notes = [];
      if (flow.alreadyHere > 0) notes.push(note("checkRing", `${counted(flow.alreadyHere, "task")} already on this computer ${flow.alreadyHere === 1 ? "is" : "are"} left alone.`, "green"));
      if (flow.pointedNow > 0) {
        notes.push(note("checkRing", `${counted(flow.pointedNow, "task")} already on this computer ${flow.pointedNow === 1 ? "is" : "are"} pointed at ${flow.pointedNow === 1 ? "its folder" : "their folders"}, found now.`, "green"));
      }
      if (flow.deletedHere > 0) notes.push(note("trash", `${counted(flow.deletedHere, "task")} ${flow.deletedHere === 1 ? "was" : "were"} deleted for good on this computer and won’t come back.`));
      if (flow.automations > 0) notes.push(note("clock", `${counted(flow.automations, "scheduled automation")} arrive${flow.automations === 1 ? "s" : ""} switched off.`));
      // The page cannot close ZCode for the person, as the Mac app does: it asks.
      if (state.zcodeRunning) notes.push(note("warning", "ZCode is open. Quit it before you bring everything over.", "orange"));
      if (flow.noFolderHere > 0) notes.push(note("warning", withoutFolder(flow.noFolderHere, true), "orange"));
      if (notes.length > 0) shown.push(h("div", { class: "group" }, ...notes));
    }
    if (flow.warnings.length > 0) shown.push(warnings(flow.warnings));
    return shown;
  }

  /** What it means that a project is here without its main folder, and how that is mended. */
  function withoutFolder(count, howToMend) {
    const one = count === 1;
    const said = `${counted(count, "project")} ${one ? "is" : "are"} here without ${one ? "its folder" : "their folders"}: ZCode starts no new task in ${one ? "it" : "them"}, and ${one ? "its tasks" : "their tasks"} cannot run commands, until ${one ? "the folder is" : "they are"} on this computer.`;
    return howToMend ? `${said} Once ${one ? "its folder is" : "their folders are"} here, point ${one ? "it" : "them"} at ${one ? "the folder" : "the folders"} from here, with a file or without one: nothing is brought over twice.` : said;
  }

  function everyFolder(flow) {
    return [...flow.projects.flatMap((project) => project.folders), ...flow.looseFolders];
  }

  function missingBanner(missing, searchNote) {
    return h("div", { class: "missing", role: "status" },
      h("div", { class: "missing-text" },
        icon("search", { extra: "orange" }),
        h("div", { class: "missing-text-body" },
          h("h2", { class: "headline" }, `${counted(missing.length, "folder")} from the old computer ${missing.length === 1 ? "has" : "have"} not been found here yet`),
          h("p", { class: "callout secondary" }, "ZCode needs a project’s folder to exist: without it, the project gets no new task and its tasks cannot run commands. Point at the folder that holds your work on this computer, and ZCode Transfer matches the rest by git remote or by name."),
          searchNote ? h("p", { class: "callout" }, searchNote) : null)),
      h("div", { class: "missing-actions" },
        button("Look for My Projects…", () => lookForProjects(), { key: "look" }),
        button("Continue Without Them", skipAll, { title: "Brings the tasks over with the folder paths they had on the old computer. Those projects get no new task, and their tasks cannot run commands, until their folders are here" })),
      typing?.kind === "look" ? typePath("Type the folder that holds your projects:", "Look Here") : null,
      pending?.noteFor === "look" ? h("p", { class: "callout secondary" }, pending.note) : null);
  }

  /** Looks through a folder for every missing project folder at once: one chosen with the system's own chooser, or typed in. */
  function lookForProjects(root) {
    act(root ? "Looking for your projects…" : "", async () => {
      const answer = await step("POST", "/api/look", root ? { root } : {});
      typing = null;
      // Where there is no chooser on this system, the folder can be typed in instead.
      if (answer.chosen?.unavailable) typing = { kind: "look", value: "" };
    }, { modal: Boolean(root), note: root ? "" : "Choose a folder in the dialog that opened. To stop, close it.", noteFor: "look" });
  }

  function skipAll() {
    act("Checking the transfer file…", () => step("POST", "/api/skip-all"));
  }

  function projectRow(project) {
    return h("div", { class: "project" },
      icon("folder", { extra: "text-accent" }),
      h("div", { class: "project-body" },
        h("div", { class: "project-name" },
          h("span", { class: "headline" }, project.name),
          project.joinsExisting ? h("span", { class: "tag" }, `added to your “${project.joinsExisting}”`) : null,
          project.arrivesAs ? h("span", { class: "tag" }, `arrives as “${project.arrivesAs}”`) : null,
          project.pointed ? h("span", { class: "tag" }, "already here; pointed at its folder") : null,
          h("span", { class: "callout secondary project-tasks" }, counted(project.taskCount, "task"))),
        ...project.folders.map(folderLine)));
  }

  function looseTasks(flow) {
    return h("div", { class: "group" },
      h("h2", { class: "headline" }, icon("tray", { extra: "text-accent" }), `${counted(flow.looseTaskCount, "task")} not in any project`),
      flow.looseFolders.length === 0
        ? h("p", { class: "callout secondary" }, "They keep the folders they had on the old computer.")
        : h("div", { class: "card" }, ...flow.looseFolders.flatMap((folder, index) => [
          index > 0 ? h("div", { class: "hairline" }) : null,
          h("div", { class: "loose-folder" }, folderLine(folder)),
        ])));
  }

  /** One folder: whether it is here, where, and what can be done about it when it is not. */
  function folderLine(folder) {
    const typingHere = typing?.kind === "folder" && typing.old === folder.original;
    const waitingHere = pending?.noteFor === folder.original;
    const body = [];
    if (folder.found) {
      body.push(pathText(folder.mapped, folder.mapped !== folder.original));
      if (folder.how) {
        body.push(h("span", { class: "caption secondary" }, folder.mapped === folder.original ? folder.how : `was ${displayPath(folder.original)} · ${folder.how}`));
      }
    } else if (folder.skipped) {
      body.push(pathText(folder.original, false));
      body.push(h("span", { class: "caption secondary" }, folder.primary ? "is not on this computer: ZCode starts no new task in the project, and its tasks cannot run commands, until its folder is here" : "is not on this computer; tasks keep the path they had"));
    } else {
      body.push(pathText(folder.original, true));
      body.push(h("span", { class: "caption orange" }, folder.taskTitle ? `for the task “${folder.taskTitle}”: not on this computer yet` : "is not on this computer yet"));
    }
    const line = h("div", { class: "folder" },
      icon(folder.found ? "checkCircle" : folder.skipped ? "minusCircle" : "warning", { extra: folder.found ? "green" : folder.skipped ? "secondary" : "orange" }),
      h("span", { class: "vh" }, folder.found ? "Found" : folder.skipped ? "Continuing without this folder" : "Not found"),
      h("div", { class: "folder-body" }, ...body, waitingHere ? h("p", { class: "caption secondary" }, pending.note) : null),
      h("div", { class: "folder-actions" },
        folder.skipped
          ? button("Look Again", () => unskip(folder), { small: true, key: `again-${folder.original}` })
          : folder.found
            ? null
            : [
              button("Choose Folder…", () => chooseFolder(folder), { small: true, key: `choose-${folder.original}` }),
              button("Continue Without", () => skip(folder), { small: true, key: `skip-${folder.original}` }),
            ]));
    return h("div", { class: "folder-line" }, line, typingHere ? typePath("Type the folder it is in now:", "Use This Folder") : null);
  }

  /** The person points at one folder for one exported folder. */
  function chooseFolder(folder) {
    const what = folder.taskTitle ? `the task “${folder.taskTitle}”` : "it";
    act("", async () => {
      const answer = await step("POST", "/api/pick-folder", { message: `Choose the folder for ${what} on this computer` });
      typing = null;
      if (answer.chosen?.path) await step("POST", "/api/folder", { old: folder.original, path: answer.chosen.path });
      // Where there is no chooser on this system, the folder can be typed in instead.
      else if (answer.chosen?.unavailable) typing = { kind: "folder", old: folder.original, value: "" };
    }, { modal: false, note: "Choose a folder in the dialog that opened. To stop, close it.", noteFor: folder.original });
  }

  function skip(folder) {
    act("Checking the transfer file…", () => step("POST", "/api/skip", { mapped: folder.mapped }));
  }

  function unskip(folder) {
    act("Checking the transfer file…", () => step("POST", "/api/unskip", { mapped: folder.original }));
  }

  /** Where the system has no folder chooser, a path can be typed in: `~` for the home folder works. */
  function typePath(label, actionLabel) {
    const placeholder = { win32: "C:\\Users\\you\\Projects", darwin: "/Users/you/Projects", linux: "/home/you/projects" }[state.platform];
    return h("label", { class: "type-path" },
      h("span", { class: "caption" }, label),
      h("input", {
        class: "field",
        value: typing.value,
        placeholder,
        autocomplete: "off",
        spellcheck: "false",
        "aria-label": label,
        dataset: { key: `type-${typing.kind}` },
        oninput: (event) => {
          typing.value = event.target.value;
        },
        onkeydown: (event) => {
          if (event.key !== "Enter") return;
          event.preventDefault();
          useTypedPath();
        },
      }),
      button(actionLabel, useTypedPath, { key: `use-${typing.kind}` }),
      button("Cancel", () => {
        typing = null;
        render();
      }));
  }

  function useTypedPath() {
    const path = typing.value.trim();
    if (path === "") return;
    if (typing.kind === "look") lookForProjects(path);
    else {
      const { old } = typing;
      act("Checking the transfer file…", async () => {
        await step("POST", "/api/folder", { old, path });
        typing = null;
      });
    }
  }

  function bringOver() {
    act("Bringing everything over…", () => step("POST", "/api/bring-over"));
  }

  function doneResult(flow) {
    return h("section", { class: "result" },
      icon("checkCircle", { size: 54, extra: "result-icon green" }),
      h("h1", { class: "title", tabindex: "-1" }, doneTitle(flow)),
      flow.resultPointed > 0 && flow.resultTasks + flow.resultProjects > 0
        ? note("checkRing", `${counted(flow.resultPointed, "task")} already on this computer ${flow.resultPointed === 1 ? "is" : "are"} pointed at ${flow.resultPointed === 1 ? "its folder" : "their folders"}.`, "green")
        : null,
      flow.noFolderHere > 0 ? note("warning", withoutFolder(flow.noFolderHere, true), "orange") : null,
      zcodeOpened
        ? note("checkRing", "ZCode is opening. Your projects are in its sidebar.", "green")
        : h("div", { class: "group" },
          note("sidebar", "Open ZCode to find your projects in its sidebar."),
          h("div", { class: "result-actions" }, button("Open ZCode", openZCode, { key: "open-zcode" }))),
      flow.backup
        ? h("div", { class: "backup-card" },
          icon("drive", { extra: "secondary" }),
          h("div", { class: "backup-body" },
            h("span", { class: "callout" }, "A copy of ZCode’s data from just before is kept in:"),
            pathText(flow.backup.parent, true)),
          button({ darwin: "Show in Finder", win32: "Show in Explorer", linux: "Show in Folder" }[state.platform] ?? "Show in Folder", () => showBackup(flow.backup), { small: true, key: "show-backup" }))
        : null);
  }

  /** What the done screen is about: what came over, or what was pointed at its folder when nothing did. */
  function doneTitle(flow) {
    if (flow.resultTasks + flow.resultProjects === 0 && flow.resultPointed > 0) {
      return flow.resultPointed === 1 ? "Pointed 1 task at its folder" : `Pointed ${counted(flow.resultPointed, "task")} at their folders`;
    }
    return `Brought over ${counted(flow.resultProjects, "project")} and ${counted(flow.resultTasks, "task")}`;
  }

  function openZCode() {
    act("", async () => {
      const answer = await step("POST", "/api/open-zcode");
      if (!answer.opened) throw new Refused("ZCode could not be opened from here. Open it yourself.");
      zcodeOpened = true;
    }, { modal: false });
  }

  function showBackup(backup) {
    act("", () => step("POST", "/api/reveal", { backup: backup.id }), { modal: false });
  }

  function askUndo(backup) {
    const at = when(backup.createdAt);
    askQuestion("Undo this import?",
      `ZCode goes back to how it was right before the import at ${at}. Anything you did in ZCode since then is lost as well. Quit ZCode first, if it is open.`,
      "Undo It").then((yes) => {
      if (yes) act("Putting ZCode back as it was…", () => step("POST", "/api/undo", { id: backup.id }));
    });
  }

  // ---- The buttons along the bottom -------------------------------------------------------------

  function bottomBar() {
    const [leading, trailing] = barButtons();
    if (!leading && !trailing) return null;
    return h("footer", { class: "bar" }, h("div", { class: "bar-inner" }, leading, h("div", { class: "spacer" }), trailing));
  }

  function barButtons() {
    if (screen === "save") {
      const save = state.save;
      return [
        button("Back", goBack, { key: "back" }),
        save.stage === "saved"
          ? button("Done", goHome, { primary: true, key: "done" })
          : button("Save Transfer File…", saveFile, { primary: true, key: "save", disabled: save.stage !== "ready", title: "Saves one file that you then move to your new computer" }),
      ];
    }
    const flow = state.bringOver;
    if (flow.stage === "choosing") return [button("Back", goBack, { key: "back" }), null];
    if (flow.stage === "reviewing") {
      const missing = everyFolder(flow).some((folder) => !folder.found && !folder.skipped);
      return [
        button("Back", anotherFile, { key: "back" }),
        flow.nothingToDo
          ? button("Done", anotherFile, { primary: true, key: "done" })
          : button("Bring Over", bringOver, { primary: true, key: "bring-over", disabled: missing, title: missing ? "Find the missing folders first, or continue without them" : "" }),
      ];
    }
    return [
      button("Bring Over Another File", anotherFile, { key: "another" }),
      [
        flow.backup ? button("Undo This Import…", () => askUndo(flow.backup), { danger: true, key: "undo", title: "Puts ZCode back as it was before this import" }) : null,
        button("Done", goHome, { primary: true, key: "done" }),
      ],
    ];
  }

  function goHome() {
    act("", async () => {
      await step("POST", "/api/home");
      zcodeOpened = false;
      downloaded = false;
      typing = null;
      show("welcome");
    });
  }

  /** The way back: from a file being looked at to the drop zone, from anywhere else to the first screen. */
  function goBack() {
    if (screen === "bringOver" && state.bringOver.stage !== "choosing") anotherFile();
    else goHome();
  }

  function anotherFile() {
    act("", async () => {
      await step("POST", "/api/another");
      zcodeOpened = false;
      typing = null;
    });
  }

  document.addEventListener("keydown", (event) => {
    if (event.key !== "Escape" || pending || document.querySelector("dialog[open]")) return;
    // A path being typed in is what Esc puts away first.
    if (typing) {
      typing = null;
      render();
      return;
    }
    const inField = event.target instanceof Element && event.target.closest("input, textarea");
    if (!inField) goBack();
  });

  // ---- Questions -------------------------------------------------------------------------------

  /** Asks before something that cannot be taken back. Answers whether the person went ahead. */
  function askQuestion(title, text, confirmLabel) {
    return new Promise((resolve) => {
      const cancel = button("Cancel", () => dialog.close(false));
      const dialog = h("dialog", { "aria-labelledby": "question-title", oncancel: (event) => {
        event.preventDefault();
        dialog.close(false);
      } },
        h("h2", { class: "dialog-title", id: "question-title" }, title),
        h("p", { class: "dialog-text" }, text),
        h("div", { class: "dialog-buttons" }, cancel, button(confirmLabel, () => dialog.close(true), { danger: true })));
      dialog.addEventListener("close", () => {
        dialog.remove();
        resolve(dialog.returnValue === "true");
      });
      document.body.append(dialog);
      dialog.showModal();
      cancel.focus();
    });
  }

  // ---- When the tab closes ---------------------------------------------------------------------

  // Tells the app, which ends the run once this tab does not come back. A reload comes back.
  window.addEventListener("pagehide", () => {
    if (disconnected || !navigator.sendBeacon) return;
    navigator.sendBeacon("/api/bye", new Blob([JSON.stringify({ token })], { type: "application/json" }));
  });
  window.addEventListener("pageshow", (event) => {
    if (event.persisted && !disconnected) act("", () => step("GET", "/api/state"));
  });

  // ---- Pieces ----------------------------------------------------------------------------------

  function problemBanner(problem) {
    return h("div", { class: "banner" },
      h("div", { class: "banner-box", role: "alert" },
        icon("warning", { extra: "orange banner-icon" }),
        h("div", { class: "banner-text" },
          h("span", { class: "headline" }, problem.title),
          problem.text ? h("span", { class: "callout secondary" }, problem.text) : null),
        button("", dismissProblem, { quiet: true, key: "dismiss", title: "Dismiss", "aria-label": "Dismiss" }, icon("close"))));
  }

  function dismissProblem() {
    act("", async () => {
      if (state.problem) await step("POST", "/api/dismiss");
      else render();
    });
  }

  function workingOverlay(text) {
    return h("div", { class: "overlay", role: "status" },
      h("div", { class: "overlay-card" }, h("div", { class: "spinner", "aria-hidden": "true" }), text ? h("span", { class: "callout" }, text) : null));
  }

  function header(title, subtitle) {
    return h("div", { class: "header" }, h("h1", { class: "title", tabindex: "-1" }, title), h("p", { class: "callout secondary" }, subtitle));
  }

  function note(symbol, text, tone = "") {
    return h("p", { class: "note" }, icon(symbol, { extra: tone }), h("span", { class: "callout secondary" }, text));
  }

  function warnings(list) {
    return h("div", { class: "warnings", role: "group", "aria-label": "Warnings" },
      ...list.map((warning) => h("p", { class: "warning" }, icon("warning", { extra: "orange" }), h("span", { class: "callout" }, warning))));
  }

  function button(label, onClick, { primary = false, danger = false, small = false, quiet = false, key = "", disabled = false, title = "" } = {}, ...leading) {
    return h("button", {
      type: "button",
      class: `button${primary ? " primary" : ""}${danger ? " danger" : ""}${small ? " small" : ""}${quiet ? " quiet" : ""}`,
      disabled: disabled || pending !== null,
      title: title || undefined,
      dataset: key ? { key } : undefined,
      onclick: onClick,
    }, ...leading, label);
  }

  function pathText(path, prominent) {
    return h("span", { class: `path${prominent ? " prominent" : ""}`, title: path }, displayPath(path));
  }

  /** A path the way people write it: the home folder shown as `~`. */
  function displayPath(path) {
    const home = state.home;
    return path === home || path.startsWith(`${home}/`) || path.startsWith(`${home}\\`) ? `~${path.slice(home.length)}` : path;
  }

  /** The last part of a path, whichever system wrote it. */
  function fileName(path) {
    return path.slice(Math.max(path.lastIndexOf("/"), path.lastIndexOf("\\")) + 1);
  }

  function counted(number, singular, plural) {
    return `${number} ${number === 1 ? singular : plural ?? `${singular}s`}`;
  }

  function byteCount(bytes) {
    const [value, unit] = bytes >= 1e9 ? [bytes / 1e9, "gigabyte"] : bytes >= 1e6 ? [bytes / 1e6, "megabyte"] : bytes >= 1e3 ? [bytes / 1e3, "kilobyte"] : [bytes, "byte"];
    return new Intl.NumberFormat(undefined, { style: "unit", unit, maximumFractionDigits: unit === "byte" ? 0 : 1 }).format(value);
  }

  function when(millis, options = { dateStyle: "medium", timeStyle: "short" }) {
    return new Intl.DateTimeFormat(undefined, options).format(new Date(millis));
  }

  /**
   * Makes an element. Nothing here is ever HTML: a name from a file is a name, and is shown
   * as text whatever is in it.
   */
  function h(tag, properties, ...children) {
    const element = document.createElement(tag);
    for (const [name, value] of Object.entries(properties ?? {})) {
      if (value === undefined || value === null || value === false || value === "") continue;
      if (name === "class") element.className = value;
      else if (name === "dataset") Object.assign(element.dataset, value);
      else if (name.startsWith("on")) element.addEventListener(name.slice(2), value);
      else if (value === true) element.setAttribute(name, "");
      else element.setAttribute(name, String(value));
    }
    append(element, children);
    return element;
  }

  function append(element, children) {
    for (const child of children) {
      if (child === undefined || child === null || child === false || child === "") continue;
      if (Array.isArray(child)) append(element, child);
      else element.append(child instanceof Node ? child : document.createTextNode(child));
    }
  }

  // ---- Icons -----------------------------------------------------------------------------------
  // Drawn here, in the style of the system's own: a 16-point square, lines 1.5 wide, round ends.

  const ICONS = {
    checkCircle: { fill: ["M8 1a7 7 0 1 1 0 14A7 7 0 0 1 8 1z"], mark: ["M4.8 8.3l2.1 2.1 4.3-4.8"] },
    checkRing: { stroke: ["M8 1.5a6.5 6.5 0 1 1 0 13 6.5 6.5 0 0 1 0-13z", "M5 8.3l2 2 4-4.6"] },
    clock: { stroke: ["M8 1.5a6.5 6.5 0 1 1 0 13 6.5 6.5 0 0 1 0-13z", "M8 4.5V8l2.3 1.4"] },
    close: { stroke: ["M4.5 4.5l7 7", "M11.5 4.5l-7 7"] },
    download: { stroke: ["M8 1.5v8", "M5 6.5l3 3 3-3", "M2.5 9.5v3a1 1 0 0 0 1 1h9a1 1 0 0 0 1-1v-3"] },
    drive: { stroke: ["M3 8.5h10a1 1 0 0 1 1 1v2.5a1 1 0 0 1-1 1H3a1 1 0 0 1-1-1V9.5a1 1 0 0 1 1-1z", "M3.6 8.5 5 3.9a1 1 0 0 1 1-.7h4a1 1 0 0 1 1 .7l1.4 4.6", "M11.6 10.9h.1"] },
    folder: { fill: ["M2 4.5A1.5 1.5 0 0 1 3.5 3h2.6a1 1 0 0 1 .7.3l1.2 1.2h4.5A1.5 1.5 0 0 1 14 6v5.5a1.5 1.5 0 0 1-1.5 1.5h-9A1.5 1.5 0 0 1 2 11.5z"] },
    history: { stroke: ["M3 2v3.2h3.2", "M3.3 5a5.3 5.3 0 1 1-.6 4.3"] },
    lock: { stroke: ["M4.5 7.5v-2a3.5 3.5 0 0 1 7 0v2", "M3.5 7.5h9v5a1 1 0 0 1-1 1h-7a1 1 0 0 1-1-1z"] },
    minusCircle: { fill: ["M8 1a7 7 0 1 1 0 14A7 7 0 0 1 8 1z"], mark: ["M5 8h6"] },
    search: { stroke: ["M7 2.5a4.5 4.5 0 1 1 0 9 4.5 4.5 0 0 1 0-9z", "M10.5 10.5 14 14"] },
    sidebar: { stroke: ["M2.5 4.5A1.5 1.5 0 0 1 4 3h8a1.5 1.5 0 0 1 1.5 1.5v7A1.5 1.5 0 0 1 12 13H4a1.5 1.5 0 0 1-1.5-1.5z", "M6 3v10", "M8 6h3.5", "M8 8.5h3.5"] },
    tray: { stroke: ["M2 9.5V5a1 1 0 0 1 1-1h10a1 1 0 0 1 1 1v4.5", "M2 9.5V11a1 1 0 0 0 1 1h10a1 1 0 0 0 1-1V9.5", "M2 9.5h3.3a1 1 0 0 1 .9.6l.3.6a1 1 0 0 0 .9.6h3.2a1 1 0 0 0 .9-.6l.3-.6a1 1 0 0 1 .9-.6H14"] },
    trash: { stroke: ["M2.5 4.5h11", "M5.5 4.5V3.2a.7.7 0 0 1 .7-.7h3.6a.7.7 0 0 1 .7.7v1.3", "M4 4.5l.6 8.3a1 1 0 0 0 1 .9h4.8a1 1 0 0 0 1-.9l.6-8.3", "M6.6 7v4", "M9.4 7v4"] },
    upload: { stroke: ["M8 10V2.5", "M5 5.5 8 2.5l3 3", "M2.5 9v3.5a1 1 0 0 0 1 1h9a1 1 0 0 0 1-1V9"] },
    warning: { fill: ["M8 1.9a.9.9 0 0 1 .78.45l6.2 10.2a.9.9 0 0 1-.78 1.35H1.8a.9.9 0 0 1-.78-1.35L7.22 2.35A.9.9 0 0 1 8 1.9z"], mark: ["M8 5.5v4", "M8 12.4v.1"] },
  };

  function icon(name, { size = 16, extra = "" } = {}) {
    const { fill = [], stroke = [], mark = [] } = ICONS[name];
    const svg = svgElement({ viewBox: "0 0 16 16", width: size, height: size, fill: "none", stroke: "currentColor", "stroke-width": "1.5", "stroke-linecap": "round", "stroke-linejoin": "round", "aria-hidden": "true", class: `icon${extra ? ` ${extra}` : ""}` });
    for (const [paths, attributes] of [[fill, { fill: "currentColor", stroke: "none" }], [stroke, {}], [mark, { class: "mark", fill: "none" }]]) {
      for (const d of paths) svg.append(svgElement({ d, ...attributes }, "path"));
    }
    return svg;
  }

  /** The app's mark: two arrows, as on its icon. */
  function emblem() {
    const svg = svgElement({ viewBox: "0 0 32 32", width: 76, height: 76, fill: "none", stroke: "#fff", "stroke-width": "2.8", "stroke-linecap": "round", "stroke-linejoin": "round", "aria-hidden": "true" });
    // One arrow points left, the other right.
    for (const d of ["M13 8.5 9.5 12l3.5 3.5", "M9.5 12h13", "M19 16.5 22.5 20l-3.5 3.5", "M22.5 20h-13"]) svg.append(svgElement({ d }, "path"));
    return svg;
  }

  function svgElement(attributes, tag = "svg") {
    const element = document.createElementNS(SVG, tag);
    for (const [name, value] of Object.entries(attributes)) element.setAttribute(name, String(value));
    return element;
  }

  // ---- Start -----------------------------------------------------------------------------------

  // Until the app says which system this is, the browser's own idea of it decides the look.
  const hinted = navigator.userAgentData?.platform ?? navigator.platform ?? "";
  document.documentElement.dataset.platform = /win/i.test(hinted) ? "win32" : /mac|iphone|ipad/i.test(hinted) ? "darwin" : "linux";

  render();
  if (token) connect();
  // A token arriving in the address later, in a page opened without one, is taken too.
  window.addEventListener("hashchange", () => {
    const arrived = takeToken();
    if (!arrived || token) return;
    token = arrived;
    disconnected = false;
    wasConnected = false;
    screen = "welcome";
    connect();
  });

  async function connect() {
    await act("", async () => {
      await step("GET", "/api/state");
      document.documentElement.dataset.platform = state.platform;
    });
  }
})();
