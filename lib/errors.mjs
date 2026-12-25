// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: 2026 Dan Park <dpark.sports@gmail.com>

/** A failure the user can act on. Printed without a stack trace. */
export class UserError extends Error {
  constructor(message, { detail } = {}) {
    super(message);
    this.name = "UserError";
    this.detail = detail;
  }
}
