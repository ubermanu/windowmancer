WMCR-WORKSPACE(1)

# NAME

wmcr-workspace - open the windows of a folder or of a Claude conversation

# SYNOPSIS

*wmcr-workspace* *new*|*resume*

# DESCRIPTION

*wmcr-workspace* fills a new *wmcr*(1) context with windows, side by side in
columns.

*new*
	Pick a folder and open the windows of its layout. The folder is created if
	it does not exist.

*resume*
	Pick a past Claude Code conversation and open it again, with the windows it
	was launched with. A conversation that was not launched from here gets one
	window. A conversation that is still open gets the focus. Conversations of
	the other windows are left where they are if they are still open.

A window that does not show up within 30 seconds is given up on, with a
notification. The others stay.

# LAYOUT FILE

The file _.wmcr.kdl_ in a folder describes its windows. Without it, the folder
gets the default layout of the configuration.

```
column 50 { run "claude" }
column 50 {
  open "http://localhost:8080"
  run "npm run dev" height=35
}
```

*column* [_width_]
	A column with its windows from top to bottom. _width_ is a percentage of the
	screen. Columns without one share what is left.

*run* "_command_" [*height=*_height_]
	A terminal that runs _command_ in a shell. _height_ is a percentage of the
	column. Windows without one share what is left.

	If the first word is *claude*, the conversation can be resumed with its
	windows. It keeps the options that set up Claude, such as *--model*, but not
	the prompt.

*open* "_url_" [*height=*_height_]
	A browser window.

The file runs commands. If git tracks it, or if another user owns it, someone
else may have written it. It then needs your approval, again after each change
and in each folder.

# CONFIGURATION

The file _$XDG\_CONFIG\_HOME/windowmancer/workspace.kdl_ is optional, and so is
each setting:

```
accent "#0078d4"
terminal "foot" "--working-directory={folder}" "sh" "-c" "{command}"
terminal-app-id "foot"
browser "xdg-open" "{url}"
browser-app-id ""
name "{slot} {folder}"
layout {
  column 50 { run "claude" }
  column 50 {
    run "${EDITOR:-vi} ." height=65
    run "${SHELL:-sh}" height=35
  }
}
```

*accent*
	Color of the selection.

*terminal*, *browser*
	Program and arguments, each in quotes. _{folder}_, _{command}_ and _{url}_
	are replaced within an argument, and never split it. The browser has to open
	a new window: a new tab in an open window cannot be placed.

*terminal-app-id*, *browser-app-id*
	A program can ask a process that already runs to open the window. This app
	id then tells its window from others. Empty accepts any app id.

*name*
	Name of the new context. _{folder}_ is the last part of the path. _{slot}_
	is the lowest number from 1 that no context name starts with.

*layout*
	Layout of the folders without a layout file.

# FILES

_$XDG\_STATE\_HOME/windowmancer/sessions_
	The windows that each conversation was launched with.

_$XDG\_STATE\_HOME/windowmancer/allowed_
	One empty file per approved layout file. Remove them to be asked again.

# SEE ALSO

*wmcr*(1), *wmcrctl*(1)
