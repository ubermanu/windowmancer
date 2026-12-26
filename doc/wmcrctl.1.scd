WMCRCTL(1)

# NAME

wmcrctl - command-line interface for controlling windowmancer

# SYNOPSIS

*wmcrctl* _command_ [_subcommand_] [_command specific arguments_...]

# DESCRIPTION

*wmcrctl* is a command-line utility used to control and configure *wmcr*(1),
a *river*(1)-based Wayland tiling window manager. It sends commands to windowmancer
over a Unix domain socket and prints responses to stdout/stderr.

# VALUE SYNTAX

- _n_ : set to absolute value
- _+n_ : increment by n
- _-n_ : decrement by n

# COMMANDS

## WINDOW ACTIONS

The window _id_ is a unique window identifier following the
ext-foreign-toplevel-list-v1 protocol.

*window focus* *next*|*prev*
	Focus the next or previous window in the current workspace and output.

*window focus* _id_
	Focus a window by _id_. If the target window is not attached to the current
	workspace, this is a no-op.

*window swap* *next*|*prev*
	Swap the focused window with the next or previous window in the current
	workspace and output.

*window swap* _id_ [_id_]
	Swap two windows with each other in the current workspace. If only one window
	_id_ is given, the window is swapped with the currently focused window.
	This swap works across outputs.

*window zoom*
	Bump the focused window to the top of the layout stack. If the top
	window in the stack is already focused, bump the second window.

*window send* *next*|*prev*
	Send the focused window to the next or previous output in the current
	workspace. See also the OUTPUT ACTIONS section.

*window send* _output_name_|_output_id_
	Send the focused window to a specific output.

*window attach* _id_
	Attach the window with _id_ to the current workspace/output and focus it.

*window detach* [_id_]
	Detach the window with _id_ from the current workspace. If _id_ is omitted,
	it detaches the focused window.

*window toggle* _id_
	Toggle the attachment of _id_ in the current workspace: detach if attached,
	attach and focus if detached.

*window close* [_id_]
	Close the window with _id_. If _id_ is omitted, closes the focused
	window.

*window float*
	Toggle floating state for the focused window.

*window fullscreen*
	Toggle fullscreen state for the focused window.

*window merge* *left*|*right*
	Move the focused window into the neighboring column on the given side. This
	is only relevant for layouts that make use of columns. See *wmcr*(1)
	CONCEPTS for more information.

*window split* *left*|*right*
	Pull the focused window out of the current column to the given side. This
	is only relevant for layouts that make use of columns. See *wmcr*(1)
	CONCEPTS for more information.

*window resize* *width*|*height* _int_
	Resize the focused window along the given dimension. _int_ follows the
	VALUE SYNTAX described above.

	If the window is tiled, the layout decides how the window is resized within
	the layout.

*window resize* *width*|*height* _n_%
	With the *columns* layout, give the column of the focused window _n_ percent
	of the width, or the window _n_ percent of the height of its column. The
	other shares do not change. The sizes match the percentages once every
	column, or every window of the column, has a share and they add up to 100.
	_n_ takes no sign.

## WORKSPACE ACTIONS

*workspace new* [_name_]
	Create a new workspace. If _name_ is omitted, a default name is assigned.

*workspace switch* _name_
	Switch to the workspace named _name_.

*workspace switch* *--last*
	Switch to the previously active workspace.

*workspace rename* [_old-name_] _new-name_
	Rename a workspace. If _old-name_ is omitted, renames the current
	workspace.

*workspace close* [_name_]
	Close the workspace named _name_. If _name_ is omitted, closes the current
	workspace.

## OUTPUT ACTIONS

Outputs are addressed by _name_ (e.g. *DP-1*) or by _id_. The _id_ is a
16-digit hex string derived from the _name_ and the output's make, model and
serial.

The output order is defined from left to right in the global coordinate
space, top to bottom among outputs sharing the same x coordinate.

*output focus* *next*|*prev*
	Move focus to the next or previous output.

*output focus* _name_|_id_
	Move focus to a specific output.

## LAYOUT ACTIONS

*layout switch* *next*|*prev*
	Switch to the next or previous layout in the current workspace and output.

*layout switch* _layout_
	Switch the layout in the current workspace and output by name.

*layout set* [*--name* _layout_] _key_ _value_
	Adjust a layout parameter interactively in the current workspace and output.
	If you want to set global default values instead, see the CONFIG ACTIONS
	section.

	*--name* selects which layout to configure. If omitted, the active layout
	is used.

	_float_ and _int_ follow the VALUE SYNTAX described above.

	Supported parameters by layout.

	*stacktile*
		*primary-ratio* _float_
			Width ratio of the primary window. Default: 0.5.

		*secondary-ratio* _float_
			Height ratio of the secondary window in the right column.
			Default: 0.5.

		*overflow* *stack*|*split*
			What happens with more than three windows. *stack*: the third tile
			holds all remaining windows on top of each other. *split*: the
			right column is shared equally. Default: *stack*.

		*inner-padding* _int_
			Gap between windows.

		*outer-padding* _int_
			Gap between windows and screen edges.

	*monocle*
		*outer-padding* _int_
			Gap between window and screen edges.

	*columns*
		*inner-padding* _int_
			Gap between windows.

		*outer-padding* _int_
			Gap between window and screen edges.

	*scrolling*
		*inner-padding* _int_
			Gap between windows.

		*outer-padding* _int_
			Gap between window and screen edges.

		*offset* _int_
			Horizontal scroll position starting at the first column.

## CONFIG ACTIONS

Global window manager configuration.

_float_ and _int_ follows the VALUE SYNTAX described above.

*config set* *border-width* _int_
	Set the window border width in pixels.

*config set* *border-radius* _int_
	Draw window borders with squircle corners of this radius in pixels.
	Defaults to 0, which keeps them square. The border covers the corners of
	the window, so they still show if its color is transparent, or stick out
	if the radius is more than 6 times *border-width*.

*config set* *border-color-focused* _0xRRGGBB_|_0xRRGGBBAA_
	Set the border color of focused windows.

*config set* *border-color-captured* _0xRRGGBB_|_0xRRGGBBAA_
	Set the border color of windows with an active screen capture session. This
	has a lower priority than *focused*.

*config set* *border-color-unfocused* _0xRRGGBB_|_0xRRGGBBAA_
	Set the border color of unfocused windows.

*config set* *capture-indicator* *bar*|*none*
	A reminder that a screen capture session is active (any window or output).
	*bar* (default) overlays layer-shell areas (bars/panels such as waybar)
	with a colored rectangle. *none* disables this feature.

*config set* *capture-indicator-color* _0xRRGGBB_|_0xRRGGBBAA_
	Color of the capture indicator overlay. Default is a semi-transparent red.

*config set* *repeat* _rate_ _delay_
	Set key repeat rate (keys per second) and delay (milliseconds).

*config set* *label-mode* _mode_
	Layouts can set labels for certain windows. Available modes:

	*transient*[:_ms_]
		Labels are shown for _ms_ after a relevant state change.
		Default _ms_ is 1500ms.

	*modifier*[:_key_]
		Labels are shown while the modifier _key_ is pressed.
		Default _key_ is super.

	*always*
		Labels are always shown.

	*never*
		Labels are never shown.

*config set* *label-font* _font_spec_
	Set the font for overlay labels. The _font_spec_ follows the fontconfig
	pattern syntax. Example: "DejaVu Sans Mono:size=12"

*config set* *label-font-color* _0xRRGGBB_|_0xRRGGBBAA_
	Set the text color for overlay labels. Example: "0xFF9100"

*config set* *label-background-color* _0xRRGGBB_|_0xRRGGBBAA_
	Set the background color for overlay labels. The optional alpha channel
	controls transparency. Example: "0x231F1DE0"

*config set* *label-highlight-color* _0xRRGGBB_|_0xRRGGBBAA_
	Set the highlight accent color for overlay labels. Example: "0x3598FF"

*config set* *default-layout* _layout_
	Set the default layout for new workspaces and outputs. For available layouts,
	see the LAYOUT ACTIONS section above, or *wmcr*(1) LAYOUTS for more
	information.

*config set* _layout_ _key_ _value_
	Set global default values for _layout_. These defaults are applied when a
	new workspace or output is created. For available layouts and parameters, see
	the LAYOUT ACTIONS section above.

*config set* *cursor-theme* _string_
	Set the cursor theme name. This will also make windowmancer re-export the
	XCURSOR_THEME and XCURSOR_SIZE environment variables.

*config set* *cursor-size* _int_
	Set the cursor size in pixels. This will also make windowmancer re-export the
	XCURSOR_THEME and XCURSOR_SIZE environment variables.

## MODE ACTIONS

There are two pre-existing modes: *normal* and *locked*. *normal* is the initial
mode on startup. The *locked* mode is automatically entered while the session is
locked (e.g. due to a screenlocker). It cannot be entered or exited manually.

*mode declare* _name_
	Declare a new input mode named _name_.

*mode enter* _name_
	Switch to the input mode named _name_.

## EXIT ACTIONS

*exit* [*--windowmancer-only*]
	Exit the river compositor and end the Wayland session. With *--windowmancer-only*,
	only close windowmancer without exiting river. This may leave river in an unusable
	state.

## RUN ACTIONS

This can be used to run external commands or programs. Processes started with
this are double-forked and therefore detached from windowmancer or river.

*exec* _cmd_ [_arg_...]
	Run _cmd_ with the given arguments.

*sh* _shell_cmd_
	Run _shell_cmd_ with `/bin/sh -c`. Note that _shell_cmd_ has to
	be a single argument. This can be a command using shell pipes or even an
	inline script over multiple lines.

	Wmcrctl itself can be called within such an inline script to allow
	complex interactions with windowmancer. See the `example/init` file in the project
	repository for example uses.

## BINDING COMMANDS

*binding set* [*--repeat*] _mode_ _modifiers_ _keysym_ _action_
	Create a key binding.

	*--repeat*: If passed, activate binding repeatedly until key release.

	_mode_: Name of the _mode_ for which to create the binding. The binding is
	only activated if _mode_ is active. See also the MODE ACTIONS section.

	_modifiers_: *+*-separated list of modifier names. The following are
	availabe:

		- *Super*
		- *Shift*
		- *Control*
		- *Alt*
		- *Mod3*
		- *Mod5*
		- *None*

	*Alt* and *Super* are also known as *Mod1* and *Mod4* respectively.
	*None* allows creating bindings without modifiers.

	_keysym_: An XKB key symbol name. They are matched case-insensitive.

	For the complete list see _/usr/include/xkbcommon/xkbcommon-keysyms.h_.

	_action_: Any wmcrctl action (see above).

	Overrides an existing binding for this _mode_ _modifiers_ _keysym_ 
	combination.

*binding unset* _mode_ _modifiers_ _keysym_
	Remove the binding.

## POINTER BINDING COMMANDS

*pointer-binding set* _mode_ _modifiers_ _button_ _action_
	Create a pointer binding.

	_mode_: Name of the _mode_ for which to create the binding. The binding is
	only activated if _mode_ is active. See also the MODE ACTIONS section.

	_modifiers_: Follows the same syntax as for *binding set*.

	_button_: A Linux input event code name, commonly used are the mouse the
	buttons *BTN_LEFT*, *BTN_RIGHT*, and *BTN_MIDDLE*.

	A complete list may be found in _/usr/include/linux/input-event-codes.h_.

	_action_: Any wmcrctl action, or one of the following interactive
	actions.

	*move-window*
		Move the window under the cursor. A tiled window stays tiled and swaps
		places with the windows it is dragged over.

	*resize-window*
		Resize the window under the cursor. If the window is tiled, the layout
		decides how the window is resized within the layout.

	*scroll*
		Pan the active layout of the output under the cursor. Only has an
		effect for the *scrolling* layout.

	Overrides an existing bindind for this _mode_ _modifiers_ _button_
	combination.

*pointer-binding unset* _mode_ _modifiers_ _button_
	Remove the pointer binding.

## RULE COMMANDS

*rule add* _type_ [*--app-id* _glob_] [*--title* _glob_] [_arg_...]
	Rules match the app-id and title of windows against a _glob_ pattern.
	A _glob_ is a string that may optionally have an _\*_ at the beginning
	and/or end. A _\*_ in a _glob_ matches zero or more arbitrary characters
	in the app-id or title. Omitting *--app-id* or *--title* matches any app-id
	or title. A _glob_ containing _\*_ should be quoted to prevent the shell
	from expanding it.

	If multiple rules from the same category (e.g. *float* and *no-float*)
	match, the most recently added one takes effect. Rules from different
	categories don't interact.

	The following rule _type_ are available:

	*float* | *no-float*
		Float windows or force them to be tiled, overriding floating heuristics.

		This rule is applied when a window spawns or when its app-id or title
		changes.

	*workspace*
		Automatically route newly created windows to specific workspaces. At
		least one workspace name has to be supplied via additional arguments.

	*tearing* | *no-tearing*
		Overrides the window's presentation hint for vsync (no-tearing) or
		async (tearing). Note that while the policy is window-based, the actual
		page flipping mode is set per output. In the case of windowmancer, the mode is
		determined by the top-most fullscreen window on the output, or the most
		recently focused window if none is fullscreen.

*rule del* _type_ [*--app-id* _glob_] [*--title* _glob_]
	Delete the rule created using *rule add* with the given arguments. Note that
	e.g. *float* and *no-float* are equivalent here and will delete a *float* or
	*no-float* rule regardless. Extra arguments are ignored.

## QUERY COMMANDS

The default output format is one item per line, with tab-separated fields
where applicable, and can be used together with tools like *dmenu*(1),
*rofi*(1), or *fuzzel*(1).

The *--json* flag outputs information in a JSON structure. This provides
additional information compared to the default output and allows filtering
with tools like *jq*(1).

With the *--watch* flag, wmcrctl keeps running and prints the complete
output again whenever the relevant state in windowmancer changes. The JSON is
minified so that each update comes as one line. To filter *--watch* output
with *jq*(1), use its *--unbuffered* option so updates are processed as they
arrive.

For *list* commands, *--watch* requires *--json*.

*workspace list* [*--json*] [*--watch*]
	List all workspaces. Sorted by most-recently used order.

	In JSON mode each workspace contains its outputs, and each output the
	windows placed on it in layout order, with their position and size. See
	*wmcr*(1) CONCEPTS for the underlying model.

*window list* [*--json*] [*--watch*]
	List all windows.

	In JSON mode each window is listed once, with its app id, title and the
	workspaces it is attached to.

*output list* [*--json*] [*--watch*]
	List all outputs.

*rule list* [*--json*] [*--watch*]
	List all window rules. The _\*_ glob pattern is shown as _null_ in JSON
	mode.

*workspace get* [*--watch*]
	Print the name of the current workspace.

*output get* [*--watch*]
	Print the name of the focused output.

*window get* [*--watch*]
	Print the title of the focused window.

*mode get* [*--watch*]
	Print the name of the current input mode.

*layout get* [*--watch*]
	Print the name of the current layout.

## LAUNCH COMMANDS

These commands fill a new workspace with windows, side by side in columns. Without
an argument, a screen lets you pick the folder or the conversation.

*workspace open* [_folder_]
	Open the windows of the layout of _folder_. The screen can also create a
	folder, and approve a layout file that someone else may have written.

*workspace resume* [_id_]
	Open a past Claude Code conversation again, with the windows it was launched
	with. _id_ is the session id of Claude. A conversation that was not launched
	from here gets one window. A conversation that is still open gets the focus.
	Conversations of the other windows are left where they are if they are still
	open.

A window that does not show up within 30 seconds is given up on, with a
notification. The others stay.

## SKILL COMMANDS

These commands help coding agents such as Claude Code to use windowmancer.

*skill show*
	Print the guide that the agent skill refers to.

*skill session-start*
	Print the window _id_ of the terminal this runs in, with instructions to
	name its workspace after the task. Made for a session start hook. Prints
	nothing if the window is unknown.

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

These variables are for *workspace open* and *workspace resume*.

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

*wmcr*(1), *river*(1), *dmenu*(1), *rofi*(1), *fuzzel*(1), *jq*(1)
