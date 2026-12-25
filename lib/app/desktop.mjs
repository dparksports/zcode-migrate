// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: 2026 Dan Park <dpark.sports@gmail.com>

import { execFile, spawn } from "node:child_process";
import { access } from "node:fs/promises";
import { homedir } from "node:os";
import { dirname, join } from "node:path";
import { promisify } from "node:util";
import { defaultRunningMarkers, defaultRunningProbes, isAppRunning } from "../import.mjs";
import { defaultDataRoot } from "../stores.mjs";

const execFileAsync = promisify(execFile);

/**
 * Everything the app needs from the computer it runs on. The flow behind the
 * screens asks for none of it directly: it goes through this one object, so that
 * a test can supply a stand-in and touch nothing real, and so that the differences
 * between Windows, macOS and the Linux desktops live in this one file.
 *
 *  platform          "win32", "darwin" or "linux", for the page to use the words of that system
 *  dataRoot          where ZCode keeps its data
 *  isZCodeRunning()  whether ZCode is open
 *  openZCode()       opens it; false when it is not where this knows to look
 *  pickFolder()      the system's own folder chooser; `{ unavailable: true }` when the system has none
 *  openInBrowser()   opens the page in the person's default browser
 *  reveal()          shows a file or folder in the system's file browser
 */
export function createDesktop({ platform = process.platform, env = process.env, home = homedir() } = {}) {
  const folders = (names) => names.map((name) => env[name]?.trim()).filter(Boolean);
  const encoded = (script) => ["-NoProfile", "-NonInteractive", "-EncodedCommand", Buffer.from(script, "utf16le").toString("base64")];

  return {
    platform,
    dataRoot: defaultDataRoot(env),
    runningMarkers: defaultRunningMarkers(platform, home),
    runningProbes: defaultRunningProbes(platform),

    isZCodeRunning: () => isAppRunning(defaultRunningMarkers(platform, home), defaultRunningProbes(platform)),

    /** Opens ZCode. False when it is not installed where this knows to look. */
    async openZCode() {
      if (platform === "darwin") return launch("open", ["-b", "dev.zcode.app"]);
      if (platform === "win32") {
        // Where ZCode's installer puts it: per user by default, or in Program Files when chosen.
        const candidates = [
          ...folders(["LOCALAPPDATA"]).map((dir) => join(dir, "Programs", "ZCode", "ZCode.exe")),
          ...folders(["ProgramFiles", "ProgramW6432", "ProgramFiles(x86)"]).map((dir) => join(dir, "ZCode", "ZCode.exe")),
        ];
        for (const candidate of candidates) if (await exists(candidate)) return launch(candidate, []);
        return false;
      }
      // Linux: the package installs it under /opt; elsewhere it is on the PATH, as an AppImage would be.
      for (const candidate of ["/opt/ZCode/zcode", "/opt/zcode/zcode", "zcode"]) {
        if (candidate !== "zcode" && !(await exists(candidate))) continue;
        if (await launch(candidate, [])) return true;
      }
      return false;
    },

    /** The system's own folder chooser. Nothing is chosen when the person cancels. */
    async pickFolder({ message }) {
      if (platform === "darwin") {
        return chosen(execFileAsync("osascript", ["-e", `POSIX path of (choose folder with prompt "${applescriptString(message)}")`]));
      }
      if (platform === "win32") {
        // Windows PowerShell is on every Windows 11: nothing to download. The dialog is given a
        // window of its own so that it comes up in front of the browser.
        const script = [
          "Add-Type -AssemblyName System.Windows.Forms",
          "$dialog = New-Object System.Windows.Forms.FolderBrowserDialog",
          `$dialog.Description = '${powershellString(message)}'`,
          "$owner = New-Object System.Windows.Forms.Form -Property @{ TopMost = $true }",
          "$result = $dialog.ShowDialog($owner)",
          "if ($result -eq [System.Windows.Forms.DialogResult]::OK) {",
          "  [Console]::OutputEncoding = [System.Text.Encoding]::UTF8",
          "  Write-Output $dialog.SelectedPath",
          "}",
        ].join("\n");
        return chosen(execFileAsync("powershell.exe", ["-NoProfile", "-STA", ...encoded(script)], { windowsHide: true }));
      }
      // The desktops Ubuntu ships with: GNOME and the others that carry zenity, then KDE.
      for (const [command, args] of [
        ["zenity", ["--file-selection", "--directory", "--title", message]],
        ["kdialog", ["--getexistingdirectory", home, "--title", message]],
      ]) {
        const answer = await chosen(execFileAsync(command, args));
        if (!answer.unavailable) return answer;
      }
      return { unavailable: true };
    },

    async openInBrowser(url) {
      if (platform === "darwin") await launch("open", [url]);
      else if (platform === "win32") await launch("powershell.exe", encoded(`Start-Process '${powershellString(url)}'`));
      else await launch("xdg-open", [url]);
    },

    async reveal(path) {
      if (platform === "darwin") await launch("open", ["-R", path]);
      else if (platform === "win32") await launch("explorer.exe", [`/select,${path}`]);
      else await launch("xdg-open", [dirname(path)]);
    },
  };
}

/** Starts something for the person and does not wait for it. False when it could not be started. */
function launch(command, args, options = {}) {
  return new Promise((resolve) => {
    const child = spawn(command, args, { detached: true, stdio: "ignore", windowsHide: true, ...options });
    child.once("error", () => resolve(false));
    child.once("spawn", () => {
      child.unref();
      resolve(true);
    });
  });
}

/** What a chooser printed: a folder, nothing (cancelled), or that there is no such chooser here. */
async function chosen(run) {
  try {
    const printed = (await run).stdout.trim();
    // The chooser ends a folder with a separator; the root of a drive keeps it.
    const path = printed.length > 1 && !/^[A-Za-z]:[\\/]$/.test(printed) ? printed.replace(/[\\/]+$/, "") : printed;
    return path ? { path } : { cancelled: true };
  } catch (error) {
    if (error.code === "ENOENT") return { unavailable: true };
    // A chooser that was closed answers with an exit code and nothing else.
    return { cancelled: true };
  }
}

async function exists(path) {
  return access(path).then(
    () => true,
    () => false,
  );
}

function applescriptString(text) {
  return text.replace(/\\/g, "\\\\").replace(/"/g, '\\"');
}

function powershellString(text) {
  return text.replace(/'/g, "''");
}
