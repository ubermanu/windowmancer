# windowmancer

Task-oriented Wayland tiling window manager designed for keyboard + IPC workflows. Fork of [argen](https://codeberg.org/pkap/argen) by Peter Kaplan (modified since December 2026), based on [river](https://codeberg.org/river/river).

*Note: windowmancer is still in development. If you encounter bugs or missing features, please open an issue on [GitHub](https://github.com/ubermanu/windowmancer/issues).*

# Concept

**tl;dr: Named workspaces called *contexts*. One context is meant to be used for one task. Switching contexts should only be necessary when switching tasks.**

I tend to run into the "workspace/tag hunting" problem in every window manager I've used so far: over the course of a day (or week) I work on different tasks, sometimes interrupting them and starting new tasks. This workflow gradually "fills up" workspaces. At some point I feel lost and have trouble finding my way back to a previous task.

At the same time, workspaces force unnecessary switching. Shared tools like mail or chat often live on another workspace, so accessing them means leaving the current task.

I'm trying to solve these problems by introducing **contexts**: Named task environments that replace traditional workspaces/tags. Because contexts are named, they can be fuzzy-searched instead of remembered by position.

Windows can also be **attached** to multiple contexts, allowing shared windows to appear in the current context without switching away from it.

# Features

* Contexts are global, meaning a context spans all outputs
* No static config file, configuration is done at runtime via a custom IPC protocol + CLI client, similar to river-classic
* All window management operations can be triggered from key bindings *or* CLI
* Rich CLI query capabilities, enabling powerful scripting
* Screen capture indicators

## Layouts

## Stacktile

This layout is inspired and called after the river-classic layout generator. It has up to three tiles. If there are more than three windows in the layout, they are stacked in the third tile, or share the right column equally with `overflow split`. An overlay indicator helps the user to orientate themselves when cycling/ordering windows within the third tile.

```
-------------
|     |  2  |
|  1  |-----|
|     |  3  |
-------------
```

## Monocle

Only one full-size window is visible at a time. An overlay indicator helps to keep an overview over windows in the layout.

```
-------------
|           |
|           |
|           |
-------------
```

## Columns

Windows are arranged in columns of adjustable width.

```
-------------
|   |   |   |
|---|   |   |
|   |   |   |
-------------
```

## Scrolling

Windows are arranged in columns of adjustable width, laid out along an
infinite, horizontally scrolling strip.

```
-------------
    |   |
----|   |
    |   |
-------------
```

# Building

The following dependencies are necessary to compile windowmancer.

* zig 0.17
* wayland
* xkbcommon
* pixman
* fcft (and tllist, which its pkg-config file requires)
* libevdev
* scdoc (optional, for man page generation)

Then run:

```
zig build -Doptimize=ReleaseSafe --prefix ~/.local install
```

If you are using Nix, you can skip the dependencies above and run:

```
nix profile add github:ubermanu/windowmancer
```

# Usage

windowmancer requires river 0.4.8 or later.

Add `wmcr` to the river `init` file or directly run `river -c wmcr`.

On startup windowmancer will run an executable file at `$XDG_CONFIG_HOME/windowmancer/init` if such an executable exists. If `$XDG_CONFIG_HOME` is not set, `~/.config/windowmancer/init` will be used instead.

Usually this executable is a shell script that configures windowmancer via `wmcrctl` calls. For an example, see [example/init](example/init).

For complete documentation see the [wmcr(1)](doc/wmcr.1.scd) and [wmcrctl(1)](doc/wmcrctl.1.scd) man pages.

## Workspaces

`wmcr-workspace new` opens the windows of a folder in a new context. `wmcr-workspace resume` reopens a past Claude Code conversation with its windows. Bind them to keys:

```
wmcrctl binding set normal Super N exec wmcr-workspace new
wmcrctl binding set normal Super R exec wmcr-workspace resume
```

A `.wmcr.kdl` file in the folder describes the windows:

```
column 50 { run "claude" }
column 50 {
  open "http://localhost:8080"
  run "npm run dev" height=35
}
```

The file is personal, so keep it out of git: add `.wmcr.kdl` to `~/.config/git/ignore`.

See [wmcr-workspace(1)](doc/wmcr-workspace.1.scd) for the terminal, the browser and the layout file.
