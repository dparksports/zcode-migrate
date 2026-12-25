// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: 2026 Dan Park <dpark.sports@gmail.com>

/**
 * What the engine reports about a transfer, in words for someone who has never
 * seen a command line. Left out: advice about command-line options, since the
 * screens deal with those cases by showing the folders and asking what to do. A
 * report that is not recognised here is shown as it is, so that nothing is kept
 * from the person. The Swift engine says the same words (`plainWarnings` in
 * TransferModel.swift); keep the two saying the same thing.
 */
export function plainWarnings(warnings) {
  const shown = [];
  for (const warning of warnings) {
    // The screen counts the tasks without a project.
    if (warning.endsWith("are exported as uncategorized.")) continue;
    if (warning.startsWith("Not carried by this prototype: ")) {
      shown.push("Usage statistics and workflow logs are not in the file.");
    } else if (leadingNumber(warning) !== null && warning.endsWith("task(s) were running at export time and are exported as idle.")) {
      const count = leadingNumber(warning);
      shown.push(
        `${counted(count, "task")} ${count === 1 ? "was" : "were"} still running when the file was saved. ${count === 1 ? "It comes" : "They come"} over as not running.`,
      );
    } else if (leadingNumber(warning) !== null && warning.endsWith("CLI session(s) have no task row and were not exported.")) {
      const count = leadingNumber(warning);
      shown.push(
        `${counted(count, "conversation")} from the command line ${count === 1 ? "has" : "have"} no task in ZCode, and ${count === 1 ? "is" : "are"} not in the file.`,
      );
    } else if (leadingNumber(warning) !== null && warning.endsWith(" session_input row(s) have an id this computer already has for another conversation, and are imported under new ids.")) {
      const count = leadingNumber(warning);
      shown.push(
        `${counted(count, "queued message")} in the file ${count === 1 ? "has" : "have"} the same id as ${count === 1 ? "one" : "ones"} already on this computer. ${count === 1 ? "It comes" : "They come"} over under ${count === 1 ? "a new id" : "new ids"}; nothing here is replaced.`,
      );
    } else if (between(warning, "This ZCode has no ", " table; ") !== null && leadingNumber(after(warning, " table; ")) !== null) {
      const count = leadingNumber(after(warning, " table; "));
      shown.push(
        `The ZCode on this computer has no place for ${counted(count, "entry", "entries")} of the file (“${between(warning, "This ZCode has no ", " table; ")}”), so ${count === 1 ? "it is" : "they are"} left out.`,
      );
    } else if (warning.startsWith("meta_json of task ") && warning.endsWith(" is not valid JSON; kept as is.")) {
      shown.push("The extra details saved with one task are not in their usual form. They are brought over as they are.");
    } else if (warning.startsWith("File not listed in the manifest was ignored: ")) {
      const name = warning.slice("File not listed in the manifest was ignored: ".length).split("/").pop();
      shown.push(`Something that is not part of the transfer file was inside it (“${name}”). It was ignored.`);
    } else if (warning.endsWith("; add --map to choose one.") || warning.endsWith("or pass --allow-unresolved to keep the old paths.")) {
      // Advice about options: the folder it is about is in the list, with a way to find it.
      continue;
    } else {
      shown.push(warning);
    }
  }
  return shown;
}

/** Counts things in words: "4 projects", "1 task", "2 entries". */
export function counted(number, singular, plural) {
  return `${number} ${number === 1 ? singular : plural ?? `${singular}s`}`;
}

/** The number a report starts with, as in "3 task(s) …". */
function leadingNumber(text) {
  const digits = text.match(/^\d+/)?.[0];
  return digits ? Number(digits) : null;
}

/** What `text` holds between its `prefix` and the first `mark` after it, or null when either is missing. */
function between(text, prefix, mark) {
  if (!text.startsWith(prefix)) return null;
  const at = text.indexOf(mark, prefix.length);
  return at < 0 ? null : text.slice(prefix.length, at);
}

function after(text, mark) {
  const at = text.indexOf(mark);
  return at < 0 ? "" : text.slice(at + mark.length);
}
