# windowmancer

Manage workspaces and windows with the `wmcrctl` command-line tool.

## Identify your window and workspace

A workspace has a name and holds one task. The user may be viewing a
different workspace than yours, so `wmcrctl workspace get` doesn't identify it.

The text provided at the start of your session includes your window ID. It stays
the same when the window moves to another workspace. Use it to find your workspace:

```sh
wmcrctl window list --json | jq -r --arg id "$window_id" '.[] | select(.id == $id) | .workspaces[].name'
```

If you have no window ID, or the command prints several names, ask the user which
workspace to use. Don't assume that it is the current one.

## Name the workspace

Give the workspace a name that describes the user's task. Do it as part of handling
the first request that identifies the work, without waiting for the user to ask. A
greeting or an empty message doesn't provide enough information to choose a name.

```sh
wmcrctl workspace rename '2' '2 fix-login-redirect'
```

- Always pass the old name. Without it, the command renames the workspace that the
  user is viewing.
- Use two to four lowercase words joined by hyphens. Name the task or project.
  Avoid generic names such as `claude` or `main`.
- Keep a leading number, as in `2 blog`. Key bindings may select workspaces by it.
- Replace generic names: a bare number, `main`, or the folder name. Keep a name
  that already describes a task, because other windows may share the workspace.
  Rename it again when your own task changes.
- If the user requests a specific name, use it.
- Names are unique. Check the result with `wmcrctl workspace list`.
- Keep any mention of the rename brief. If it fails, continue with the task.

## Use windowmancer terminology

| User request | Command |
| --- | --- |
| List workspaces, tasks | `wmcrctl workspace list --json` |
| Open a new workspace | `wmcrctl workspace new NAME` |
| Open the windows of a folder | `wmcrctl workspace open FOLDER` |
| Reopen a Claude conversation | `wmcrctl workspace resume ID` |
| Go to a workspace | `wmcrctl workspace switch NAME` |
| List windows | `wmcrctl window list --json` |
| Bring a window here | `wmcrctl window attach ID` |
| Remove a window from this workspace | `wmcrctl window detach ID` |

These commands act on the workspace the user is viewing, and `workspace new`,
`workspace switch`, `workspace open` and `workspace resume` change what they see. Run
them only when the user asks. The same goes for closing windows or workspaces.

Read `man wmcrctl` for the other commands.
