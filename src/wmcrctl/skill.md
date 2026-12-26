# windowmancer

Manage contexts and windows with the `wmcrctl` command-line tool.

## Identify your window and context

A context is a named workspace that holds one task. The user may be viewing a
different context than yours, so `wmcrctl context get` doesn't identify it.

The context provided at the start of your session includes your window ID. It stays
the same when the window moves to another context. Use it to find your context:

```sh
wmcrctl window list --json | jq -r --arg id "$window_id" '.[] | select(.id == $id) | .contexts[].name'
```

If you have no window ID, or the command prints several names, ask the user which
context to use. Don't assume that it is the current one.

## Name the context

Give the context a name that describes the user's task. Do it as part of handling
the first request that identifies the work, without waiting for the user to ask. A
greeting or an empty message doesn't provide enough context to choose a name.

```sh
wmcrctl context rename '2' '2 fix-login-redirect'
```

- Always pass the old name. Without it, the command renames the context that the
  user is viewing.
- Use two to four lowercase words joined by hyphens. Name the task or project.
  Avoid generic names such as `claude` or `main`.
- Keep a leading number, as in `2 blog`. Key bindings may select contexts by it.
- Replace generic names: a bare number, `main`, or the folder name. Keep a name
  that already describes a task, because other windows may share the context.
  Rename it again when your own task changes.
- If the user requests a specific name, use it.
- Names are unique. Check the result with `wmcrctl context list`.
- Keep any mention of the rename brief. If it fails, continue with the task.

## Use windowmancer terminology

| User request | Command |
| --- | --- |
| List workspaces, tasks | `wmcrctl context list --json` |
| Open a new workspace | `wmcrctl context new NAME` |
| Open the windows of a folder | `wmcrctl workspace new FOLDER` |
| Reopen a Claude conversation | `wmcrctl workspace resume ID` |
| Go to a workspace | `wmcrctl context switch NAME` |
| List windows | `wmcrctl window list --json` |
| Bring a window here | `wmcrctl window attach ID` |
| Remove a window from this workspace | `wmcrctl window detach ID` |

These commands act on the context the user is viewing, and `context new`,
`context switch` and the `workspace` commands change what they see. Run them only when the user asks. The same
goes for closing windows or contexts.

Read `man wmcrctl` for the other commands.
