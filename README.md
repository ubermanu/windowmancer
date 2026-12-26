# windowmancer

Task-oriented tiling window manager for the [river](https://codeberg.org/river/river) Wayland compositor, controlled from the keyboard and over IPC.

windowmancer is a fork of [argen](https://codeberg.org/pkap/argen) by Peter Kaplan, modified since December 2026.

[Install](#install) | [Usage](#usage) | Man pages: [wmcr(1)](doc/wmcr.1.scd), [wmcrctl(1)](doc/wmcrctl.1.scd)

*windowmancer is still in development. If you find a bug or miss a feature, open an issue on [GitHub](https://github.com/ubermanu/windowmancer/issues).*

## Concept

**Use one named workspace, called a *context*, per task. Switch contexts only when you switch tasks.**

Every window manager I have used led me to hunt for workspaces or tags. Over a day or a week, I work on several tasks, interrupt some and start others. The workspaces fill up, and I struggle to find my way back to an earlier task.

Workspaces also force needless switching. Shared tools like mail or chat often live on another workspace, so opening them means leaving the current task.

**Contexts** address both problems. They replace workspaces and tags with named task environments. You find a context by fuzzy-searching its name instead of remembering its position.

You can also **attach** a window to several contexts. A shared window then appears in the current context, without a switch.

## Features

* Contexts are global: each one spans all outputs.
* There is no static config file. You configure windowmancer at runtime through a custom IPC protocol and its CLI client, as in river-classic.
* Key bindings *and* the CLI can trigger all window management operations.
* The CLI can query the state of windowmancer, for use in scripts.
* Indicators show when a screen capture is active.

## Layouts

### Stacktile

Inspired by the river-classic layout generator of the same name. It has up to three tiles. From the fourth window on, extra windows stack in the third tile, or share the right column equally with `overflow split`. An overlay indicator shows where you are when you cycle or reorder windows in the third tile.

```
-------------
|     |  2  |
|  1  |-----|
|     |  3  |
-------------
```

### Monocle

Shows one full-size window at a time. An overlay indicator lists the windows in the layout.

```
-------------
|           |
|           |
|           |
-------------
```

### Columns

Arranges windows in columns of adjustable width.

```
-------------
|   |   |   |
|---|   |   |
|   |   |   |
-------------
```

### Scrolling

Arranges windows in columns of adjustable width, on an infinite strip that scrolls horizontally.

```
-------------
    |   |
----|   |
    |   |
-------------
```

## Install

windowmancer requires river 0.4.8 or later.

### With Nix

The flake supports `x86_64-linux`:

```
nix profile add github:ubermanu/windowmancer
```

### From source

Install these dependencies:

* zig 0.17
* pkg-config
* wayland
* wayland-protocols
* xkbcommon
* pixman
* fcft (and tllist, which its pkg-config file requires)
* libevdev
* scdoc (optional, to build the man pages)

Then run this command in the repository:

```
zig build -Doptimize=ReleaseSafe --prefix ~/.local install
```

## Usage

Run `river -c wmcr`, or add `wmcr` to the river `init` file.

On startup, windowmancer runs the executable at `$XDG_CONFIG_HOME/windowmancer/init`, or at `~/.config/windowmancer/init` if `$XDG_CONFIG_HOME` is not set. If there is none, it shows a welcome screen. To use another path, set `$WINDOWMANCER_INIT_PATH`.

Usually this executable is a shell script that configures windowmancer via `wmcrctl` calls. For an example, see [example/init](example/init).

For complete documentation see the [wmcr(1)](doc/wmcr.1.scd) and [wmcrctl(1)](doc/wmcrctl.1.scd) man pages.
