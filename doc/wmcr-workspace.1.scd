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
gets *claude* on the left, and an editor above a shell on the right.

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

# ENVIRONMENT

*TERMINAL*
	Terminal of the *run* windows, called with *-e* and the command. It has to
	be set for a layout with such windows.

*BROWSER*
	Browser of the *open* windows, called with *--new-window* and the address.
	Without it, *xdg-open* picks the browser. It has to open a new window: a new
	tab in an open window cannot be placed.

Both may hold arguments, split at spaces.

# FILES

_$XDG\_STATE\_HOME/windowmancer/sessions_
	The windows that each conversation was launched with.

_$XDG\_STATE\_HOME/windowmancer/allowed_
	One empty file per approved layout file. Remove them to be asked again.

# SEE ALSO

*wmcr*(1), *wmcrctl*(1)
