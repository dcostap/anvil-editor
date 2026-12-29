# Anvil Editor

Shared domain language for the Anvil editor fork. This glossary records user-facing concepts and preferred names, not implementation details.

## Language

**Anvil**:
The editor application developed in this repository.
_Avoid_: Pragtical, Lite XL

**Anvil Window**:
A top-level application window that presents one Selected Project beside the Project Sidebar. Several Anvil Windows can be open at once. A Project appears in at most one Anvil Window and can move to another.
_Avoid_: Host window, Project window

**App State**:
Global editor state that persists across launches, including recent Projects, Window placement, and previous find/replace text.
It includes each Window's loaded Projects, Selected Project, and Project Sidebar visibility and folds; Dormant Projects remain dormant. It also includes whether Alt Navigation is on, and the recently closed Anvil Windows.
_Avoid_: Session

**Window Close**:
An action that closes one Anvil Window. Its Projects become Dormant. Closing the last Anvil Window ends Anvil, and the next start opens that Window again.
_Avoid_: Quit

**Close All Windows**:
An action that closes every Anvil Window and keeps them all for the next start. A Cancel keeps the Windows that are still open.
_Avoid_: Quit, Exit

**Reopen Closed Window**:
An action that opens the Anvil Window that closed last, with its placement and Projects.

**Project**:
A loaded directory root in Anvil. A project is not the whole visible editor state.
_Avoid_: Workspace, session, folder

**Selected Project**:
The Project currently presented in an Anvil Window.
_Avoid_: Active Project, Current Project, hosted app

**Project Sidebar**:
The application sidebar listing recent Projects. A loaded Project shows its Tabs and the Terminal Sessions that no Pane shows. A Terminal Session in a Pane's Navigation History shows only when it has an Unread Result or an agent that waits for an answer. A collapsed loaded Project still shows the Terminals with an Unread Result or an agent that waits for an answer. Dormant Projects are grouped by age below the loaded ones; each one shows how many of its Terminal Sessions run. Each Anvil Window lists its own Projects at the top. Projects shown in other Windows sit at the bottom, above the age groups. Selecting a Project shown in another Anvil Window brings that window to the front. The Scratch Project is the exception: it moves to the Anvil Window where the user selects it.
_Avoid_: Project panel, app switcher, side panel

**Simple Mode**:
A saved choice for users who edit text and Markdown files and do not use the Command Palette. It adds the Menu Bar and hides the Terminal and Pi buttons. It applies to all Anvil Windows until the user turns it off.
_Avoid_: User Mode, beginner mode, menu mode

**Menu Bar**:
The row of menus (File, Edit, Format, View and Help) in the Title Bar in Simple Mode, after the Project name. It shows also while the Project Sidebar is hidden. An item that cannot act now shows dim.
_Avoid_: toolbar, main menu

**Peek**:
The content of the Project Sidebar's cursor row, shown in the Project area while the Project Sidebar has the keyboard. A Peek changes nothing: the Selected Project, the keyboard, Pane History, Pane numbers, Unread Results and Terminal sizes stay as they are. A Tab row shows its Project with that Tab's Pane Group. A Dormant Project or a Project in another Anvil Window has no content to show. Activating the row selects it as usual.
_Avoid_: Preview, hover preview, quick look

**Dormant Project**:
A Project listed in an Anvil Window that is not currently loaded for editing. Selecting it loads it with its saved Workspace.
_Avoid_: unopened Project, closed Project, inactive Project

**Scratch Project**:
The one Project for files and Terminals that belong to no other Project. A file opened from outside Anvil goes there when no known Project contains it. The Project Sidebar lists it first in every Anvil Window, even when it is Dormant, as a section of loose Tabs, not as a Project. Its Terminals start in the home folder. A Project at the home folder is a different Project. It follows the user: selecting it in an Anvil Window moves it there, and a new empty Anvil Window starts with it. The Anvil Window that loses it stays open.
_Avoid_: Ghost Project, home Project, default Project

**Root Project**:
The first project loaded into Anvil, used as the default base for relative paths and project-level behavior.
_Avoid_: Primary project, main project

**External Project Directory**:
An additional directory made available to a Project for browsing and project-wide navigation while remaining distinct from the Root Project.
_Avoid_: external folder, linked folder, library folder

**Vendored Project Directory**:
A directory in or attached to a Project that contains third-party or dependency source code and is presented as a distinct named source area.
_Avoid_: vendor marker, special folder, library folder

**Project Path Role**:
The user-facing classification assigned to Root Project content, an External Project Directory, or a Vendored Project Directory.
_Avoid_: path marker, folder marker, special folder

**Project Search Scope**:
The files available to Project-wide search and indexing. Project ignore rules and hidden-path rules define the default scope.
_Avoid_: file catalog, search database

**Include Ignored Files**:
A temporary File Search or Text Search option that adds ignored files to that search. Hidden paths stay excluded.
_Avoid_: disable ignores, index ignored files

**Case Sensitive**:
A temporary search option that requires matching letter case. Fuzzy matching stays available.
_Avoid_: exact name matching

**Accent-insensitive Search**:
Fuzzy Searcher matching that treats accented Latin letters as their base letters, in both directions. The letter `ñ` stays distinct from `n`; Case Sensitive controls letter case separately.

**Search Modifier**:
A temporary option that changes the search source, file filters, or result order without changing the text to match.
Inline Search Modifiers use `modifier:value` and can combine in one search.
_Avoid_: search modification, search mode

**Workspace**:
The per-project editor state that restores open views, tabs, splits, scroll positions, selection state, extra project directories, and recently visited files.
_Avoid_: Session, app state

**Project Symbol Search**:
A search over named code symbols and Markdown headings across a loaded Project, and over the objects of the Project's Database Connections.
_Avoid_: global symbol search

**Project Usage Search**:
A search for syntactic usages of a named code symbol across a loaded Project. It does not search External Project Directories.
_Avoid_: semantic references, global references

**Contextual Member Completion**:
Autocomplete suggestions prioritized for the named container immediately before a member-access separator, such as enum members after `Color.` or class members after `Widget.`. It does not imply resolving the runtime type of an instance expression.
_Avoid_: semantic instance completion, dot autocomplete

**Buffer Word Completion**:
Autocomplete suggestions learned from ordinary word-like text in Buffers rather than from language-aware code sources.
_Avoid_: dictionary autocomplete, normal-word autocomplete

**Encoded Data**:
A long unbroken run of base64-style text inside a Buffer, such as the data of a pasted screenshot. Text search, Find, and Buffer Word Completion treat it as data rather than words.
_Avoid_: base64 blob, binary text

**Container-Owned Member Symbol**:
A named code symbol that belongs to a containing type or similar named container and is generally not valid as an unqualified completion outside that container, such as a field, method, or scoped enum member.
_Avoid_: self-scoped symbol

**Current Buffer Symbol Search**:
A search over named code symbols and Markdown headings in the active Buffer only.
_Avoid_: local symbol search, file symbol search

**Recent File**:
A file in Anvil's navigation history, ordered by last view for returning to previously viewed files. It retains when it was last viewed and last edited.
_Avoid_: recent tab, file tab history

**Navigation Place**:
A place in a Pane that the user can return to through Navigation History, including Buffer locations and stateful Views.
_Avoid_: editor-only location, browser page

**Navigation History**:
A Pane's back/forward sequence of Navigation Places, with a separate retention limit for each View. Navigation History never crosses into another Pane.
_Avoid_: file history, tab history, global history

**Buffer**:
In-memory text that can be untitled, file-backed, editable, or read-only.
_Avoid_: Document, Doc

**Changes Baseline**:
A retained Buffer state used to show later text changes through an Editor's in-file change markers.
It supplies the comparison when Git has no useful baseline or when the user sets it explicitly.
Commands that act on those visible changes use the same Changes Baseline, including patch commands scoped to the file, caret, or selection.
It does not add changes to Git status or Git Views.
An empty Untitled Buffer starts without one. A paste sets its initial Changes Baseline only when the pasted text exceeds 100 characters and supplies all non-whitespace content left in the Buffer.
An existing file without a useful Git comparison uses its contents at first open. A new file uses the same initial-paste rule as an Untitled Buffer.
The Changes Baseline remains available after Anvil restarts and after an Untitled Buffer becomes file-backed.
The user can set or replace the Changes Baseline with the Buffer's current contents at any time.
The user can clear it to return a tracked file to its Git comparison.
Project-wide set applies to text files in Project Search Scope and open editable Buffers belonging to that Project.
Open Buffers supply their current text. Unopened files supply their saved text.
Project-wide clear removes the Project's retained Changes Baselines, including those for unopened files.
_Avoid_: local commit, fake Git state

**Autosave**:
The default behavior that saves edits to file-backed Buffers without a manual save action. Save failures and disk conflicts remain visible.
_Avoid_: background save, auto-save

**Untitled Buffer**:
An editable Buffer that is not linked to a filesystem file.
_Avoid_: scratch buffer, unnamed file

**SQL Query**:
A Buffer of SQL text, either Untitled or saved as a file. A Database Connection gives it a database context for execution and symbol navigation.
_Avoid_: SQL Commander, query tab

**SQL Result**:
A read-only table returned by running a SQL Query. One run can return several SQL Results.

**SQL Session**:
A SQL Query's own open connection to its database server. Temporary tables, settings and open transactions stay in it from one run to the next. When it ends, the server rolls back its open transaction.
_Avoid_: editor connection, physical connection

**Table Design**:
An editable copy of one table's structure: its columns, keys, indexes and constraints. It gives a script that makes the table look like the copy. It never changes the database.
_Avoid_: table editor, schema editor

**Database Connection**:
A named configuration that identifies a database server, database, and authentication method for SQL Queries.
_Avoid_: database profile

**Databases Dialog**:
The Dialog for managing a Project's Database Connections.
_Avoid_: database manager, database hub

**Database Definition**:
A read-only SQL document that describes a database object. It belongs to that object's Database Connection and can contain a generated query for the object.

**Language Mode**:
The language Anvil uses to interpret a Buffer for syntax highlighting and other language-aware behavior. It is normally detected from the file name or content, but a Buffer may have an explicit Language Mode override.
_Avoid_: File type, syntax mode

**Document Formatting**:
The action that applies a Language Mode's standard layout to the complete Buffer while preserving its meaning.
_Avoid_: Reformat Code, pretty printing

**Text View**:
A View that presents a Buffer through text navigation and selection behavior. It can allow edits with specialized effects.
_Avoid_: Document View, DocView, buffer view

**Text Capture**:
A read-only Text View containing a stable textual representation of a supported View or Modal Input Owner. It includes all relevant content loaded at capture time, not only visible content.
_Avoid_: text dump, snapshot buffer, turn into a text buffer

**Line Hint**:
Non-interactive text visually anchored to a Text View line that is not part of the Buffer.
_Avoid_: Buffer hint, phantom text, inlay hint

**Fold Region**:
A range of Buffer text that a Text View can visually hide while keeping the text part of the Buffer.
_Avoid_: collapsed block, hidden lines

**Fold Widget Row**:
The visible row in a Text View that represents a collapsed Fold Region and is not part of the Buffer text.
_Avoid_: fake line, synthetic line, placeholder line

**Fold Target**:
The Buffer range chosen when the user asks Anvil to fold at the caret or selection.
_Avoid_: block-info, fold candidate

**Diagnostic Underline**:
A non-interactive underline marking a diagnostic range in a Text View.
_Avoid_: Squiggle, lint underline

**Column Guide**:
A non-interactive vertical visual marker at a configured character column in a Text View.
_Avoid_: Line guide, ruler

**Editor**:
A Text View used to edit a file-backed or untitled Buffer. Text-backed tools are not Editors, even when they use text editing behavior.
_Avoid_: Buffer, editor tab, Text View

**Standard Editor**:
An Editor that presents ordinary Buffer source without a specialized presentation mode such as Markdown Live Preview.
_Avoid_: Standard Editor Text View, normal Editor, plain Editor

**Tabular Data Preview**:
A read-only View that presents a delimiter-separated Buffer as rows and columns while the Buffer remains the source data.
_Avoid_: CSV Editor, grid editor, table editor

**Markdown Live Preview**:
An Editor mode that presents formatted Markdown inline while keeping the underlying Markdown source directly editable.
_Avoid_: Live Markdown Editor, Markdown Live Editor

**Preview-only Bullet**:
A bullet shown by Markdown Live Preview for an unordered marker that Markdown does not treat as a list item.
It does not change the source meaning.
_Avoid_: Invalid bullet, forced list item

**Preview-only Ordered Item**:
A numbered item shown by Markdown Live Preview for an ordered marker that Markdown does not treat as a list item.
It does not change the source meaning.
_Avoid_: Invalid numbered item

**Markdown Callout**:
A blockquote whose first line contains a case-insensitive `[!type]` marker, with an optional custom title and Markdown-formatted body.
_Avoid_: admonition, alert block

**Foldable Callout**:
A Markdown Callout whose type marker is followed by `+` or `-`, declaring whether its body starts expanded or collapsed while its header remains visible.
_Avoid_: collapsible callout, folded blockquote

**Footnote**:
A note in a Markdown document, written in Pandoc syntax either as a numbered footnote (a reference in the text with a one-line definition below its paragraph) or as an inline footnote (its text written in the line itself). Markdown Live Preview numbers footnotes in document order and shows each as a superscript number with a card beside the reading lane, or below its paragraph when no free space beside the lane can hold the card.
_Avoid_: margin note, sidenote, endnote

**Text Note**:
A Footnote on a stretch of prose: highlighted text followed directly by an inline footnote. Markdown Live Preview shows the text tinted and the note in a card, with no number.
_Avoid_: margin note, comment, annotation

**Heading Outline**:
A list of a Markdown document's headings in the free space left of the reading lane in Markdown Live Preview. It marks the section that the view shows, and a click on a heading goes to it. It lists the same headings as Current Buffer Symbol Search.
_Avoid_: TOC, table of contents, minimap

**Markdown Source Mode**:
An Editor mode that shows all Markdown source syntax normally instead of presenting formatted Markdown inline.
_Avoid_: Raw rendering mode

**Interactive Table Editing**:
A Markdown Live Preview behavior that keeps a Markdown table presented as an editable grid while its cells are navigated, selected, structurally changed, and edited.
_Avoid_: Table Source Mode, raw table editing

**Table Cell Selection**:
A selection of a rectangle of complete table cells in Interactive Table Editing. A selection whose two ends are in different cells of one table selects the cells between them, however the user makes it: a drag, a Shift+click, or the keyboard. The cell at the caret is its focus cell. A selection inside one cell is text, even when it covers all of the cell's text; Markdown Semantic Selection has a separate whole-cell step after the cell's text, also for empty cells. Extending a selection with the keyboard past its cell's edge selects cells, and further extension moves the focus cell, also by words or to the row's start or end. Selected cells, including empty ones, look selected as whole cells, with no caret. Typing replaces the focus cell's text and ends the selection, and the arrow keys end it from the focus cell. Edit Cells as Text turns the selected cells into one text selection in each cell, so typing edits all of them. Deleting clears the selected cells, except that when they cover whole rows or columns, those rows or columns are removed; removing all of them removes the table. Copying several cells copies a Markdown table of them; without the header row, the copy has an empty header row, and a paste into a table skips it. A paste fills cells from the top-left selected cell.
_Avoid_: Grid cursor, table highlight

**Table Source**:
One Markdown table that Live Preview shows as Markdown source, from Edit Table Source until the caret leaves the table. Its rows stay source while the user edits them, also when they are not valid table rows.
_Avoid_: Table Source Mode

**Table Handle**:
A grip in its own space on either side of a table row, including the header row, or above and below a table column, that appears on hover. Pressing it selects the whole row or column as a Table Cell Selection; with a modifier it adds the row or column to, or extends, a selection of whole rows or columns. Dragging it carries the grip along the table and moves the row or column to where it is dropped. While whole rows or columns are selected, insert buttons at the ends of the outermost grips add an empty row or column beside them. Where a row or column is too short to keep a usable grip between them, the buttons sit just past its ends.
_Avoid_: drag handle menu, table context menu

**Table Scroll**:
Horizontal scrolling of a table wider than the editor inside the table's own frame, with a scrollbar below the table. The document does not scroll sideways; moving the caret into a hidden cell scrolls the table to show it.
_Avoid_: table overflow, horizontal document scroll

**Table Formatting**:
Rewriting a Markdown table's source so every column is padded to its widest cell and the delimiter row states each column's alignment. Row, column, alignment, and sort changes apply it to the whole table as one undoable change. Typing inside a cell does not.
_Avoid_: table prettify, auto-align

**Markdown Reveal Unit**:
The smallest formatted Markdown construct whose source syntax becomes visible while it is being edited in Markdown Live Preview.
An enclosing heading also shows its source markers. Other inline constructs keep their own reveal state.
_Avoid_: Raw rendering mode

**Markdown Semantic Selection**:
A selection path that grows and shrinks through visible inline content, Markdown constructs, blocks, heading sections, and the document.
For fenced code, the path selects the code content before the complete block with its delimiters.
_Avoid_: Raw source selection

**Zoom**:
The user-facing way to make Anvil's interface and Buffer text larger or smaller without changing Buffer contents.
One Zoom applies to every Project and the Project Sidebar.
_Avoid_: Scale in user-facing command names

**Image Zoom**:
The magnification of an image inside its View or preview. It does not change the image file or interface size.

**Image Overlay**:
A viewer above the whole Anvil Window, including the Project Sidebar. It shows one image clicked in Markdown Live Preview or a Terminal View. It is not a View in a Pane.
_Avoid_: Lightbox, image popup, Markdown image overlay

**Image Size**:
The width, and optionally the height, that a Markdown image link sets for its image, such as `![[photo.png|300]]`. An image without an Image Size shows at its own size.

**Image Controls**:
The buttons and the resize corner that show on a Markdown Live Preview image under the pointer. They change the Image Size, open the Image Overlay, or select the link's target.
_Avoid_: image toolbar, embed actions

**Typography Role**:
A globally configurable text style for a semantic use such as interface text, source code, prose, emphasis, or headings.
_Avoid_: Global font, Markdown font

**Text**:
A Typography Role for names, labels, and messages shown by Views, apart from Buffer content.
_Avoid_: View Text, Content Labels, Navigation Text

**Markdown Prose**:
A Typography Role for body text and emphasis in Markdown Live Preview, apart from headings.
_Avoid_: Prose

**Editing Surface**:
A View whose primary purpose is editing or navigating a Buffer.
_Avoid_: Code context, editor context

**Surface Focus Target**:
A focusable sub-area inside a View, such as a Git list or Git diff text area.
_Avoid_: listener, split

**Local Focus Cycle**:
An action that moves through all focusable leaves in one Pane Group and wraps at each end. An ordinary Pane contributes its Current View. A compound View contributes its ordered Surface Focus Targets instead. The cycle never enters another Pane Group.
_Avoid_: global Pane cycle, internal split focus

**Selection State**:
The caret and selection state owned by a Text View.
_Avoid_: Buffer selection, shared selection

**Row Selection Mode**:
A non-editable Text View mode for selecting complete selectable rows without a text caret; other rows remain outside the selection.
Normal text editing and selection remain available outside this mode.
_Avoid_: special mode, line cursor

**Marked Row**:
A row retained in a Row Selection Mode selection when navigation moves to another row. The focused row remains selected without being marked.
_Avoid_: permanently selected row, pinned row

**Caret Trail**:
A global animated extension of the focused input caret. It follows that caret across Views and Panes.
_Avoid_: Cursor trail, mouse trail

**Selection Surrounding**:
An editing action that keeps selected text selected while placing matching delimiters around it. A multiline line-content selection may become an indented delimiter block.
_Avoid_: auto-pairing, wrapper conversion

**Shown Indentation**:
The indentation at which a caret on an empty line initially shows: where Enter would put it, or a level the user chose. The user can move the caret within that indentation without adding whitespace. Each Text View keeps its own chosen position. The first edit writes only the indentation up to that position.
_Avoid_: virtual indent, virtual space, phantom indentation, ghost indent

**Current Line Highlight**:
A background highlight that marks the visual row containing the active caret in a Text View.
_Avoid_: Line highlighting, active line highlight

**Viewport Scroll Transition**:
A short animated movement between the previous visible content position and a requested scroll position.
_Avoid_: smooth scroll, View displacement

**Middle-click Autoscroll**:
A scrolling mode started by middle-clicking a scrollable View. The click sets an anchor point.
Moving above or below the anchor scrolls up or down. Greater distance produces faster scrolling.
A small area around the anchor does not scroll. A click or key press stops the mode.

**Wrapped Visual Row**:
A visual row produced when one Buffer line wraps; it is not a separate Buffer line.
_Avoid_: Fake line, wrapped file line

**Soft-Wrap Opportunity**:
A preferred position where a Buffer line can start a new Wrapped Visual Row without inserting text.
_Avoid_: Break point, separator

**Soft-Wrap Indicator**:
A visual prefix marking a Wrapped Visual Row that continues the same Buffer line.
_Avoid_: Continuation arrow, wrapped-line marker

**Selection Mirror**:
A compatibility copy of one Text View's Selection State exposed through the Buffer for older command and plugin code.
_Avoid_: Source selection, canonical selection

**Selection Owner**:
The Text View identity attached to selection undo/redo records and temporary selection bindings.
_Avoid_: Selection session

**Root Panel**:
The top-level UI container for the editor window.
_Avoid_: App shell, main panel

**Modal Input Owner**:
The top interaction that receives all user input until it closes. Owners form a stack when one interaction covers another.
_Avoid_: priority interaction, modal popup, input-stealing View

**Keyboard Input Checker**:
A dialog that captures received keyboard input and shows key events, modifiers, and text without running editor commands.
The operating system can reserve combinations that do not reach the dialog.

**Keyboard Map**:
A View that draws keyboard keys with the commands that the live keymap binds to each key on the shown Ctrl, Alt and Shift layer. It includes navigation keys even when the physical keyboard has none.
Key labels come from the current keyboard layout. With Alt Navigation on, an Alt chord shows the stroke that it types, and the chord's own bindings show as not reached.

**Mouse-Complete Interaction**:
An interaction rule where visible keyboard-selectable or activatable items also provide mouse hover, press, selection, and activation feedback.
_Avoid_: mouse-friendly UI, basic mouse support

**Pane**:
A work area that shows one Current View and owns one Navigation History. Each Pane belongs to one Pane Group.
Automatic focus replacement skips Panes with attention marks and Snoozed Panes. If none qualify, the Project shows its Project Board or Project Launcher. Explicit navigation keeps its requested target.
_Avoid_: Left Pane, Right Pane, panel, split

**Pane History**:
The order of the Panes that the user visited across Projects in one Anvil Window. Each Pane appears once, at its last visit. Each Window has its own history. Back and Forward move through it and add no visit.
_Avoid_: global Navigation History, Pane navigation history

**Recent Pane**:
One of the Panes that had focus most recently before the current Pane, across Projects in the same Anvil Window. Recent Panes fill unused numbers after Pending Panes, newest first. A Pane gets only one number. The current Pane gets no Recent Pane number.
_Avoid_: Pane number, Tab number

**Pending Pane**:
A Pane with an Unread Result, an agent waiting for an answer, or an ended Snooze. The first three Pending Panes in each Anvil Window have numbers 1 to 3 across its Projects, newest pending event first. Reading a result removes it from the queue. An agent waiting for an answer stays pending until it stops waiting.

**Constrained Pane**:
A Pane dedicated to one owner, such as a Git Log or commit comparison.
Its Navigation History contains only Views related to that owner, including its text captures.

**Unconstrained Pane**:
A Pane that accepts unrelated ordinary Views in its Navigation History.

**Pane Number Marker**:
A Fuzzy Searcher result marker that shows the number of each numbered Pane whose Current View shows the file.
_Avoid_: open file badge, tab number

**Pane Group**:
A contiguous sequence of one or more Panes shown together. A one-Pane group fills the available work area.
_Avoid_: split group, workspace

**Tab Group**:
A named group of a Project's Tabs in the Project Sidebar, as in a web browser. It holds complete Pane Groups that stay beside each other, and moves as one block. A Tab belongs to one Tab Group or to none. A Tab Group can have a color. It stays when it has no Tab, until the user removes it. "Group" is enough where no Pane Group is meant, as in the Sidebar's menus.
_Avoid_: subgroup, section, folder

**Pane Group Rotation**:
An action that moves each Pane clockwise to the next visual position in its Pane Group. The split geometry does not change. Focus follows the moved Pane.
_Avoid_: rotate split panes, rotate tabs

**Pane Group Rebalance**:
An automatic layout update after a Pane is split, closed, or moved. A left or right change distributes width without changing height ratios. An up or down change distributes height without changing width ratios.
_Avoid_: equalize splits, resize all Panes

**Pane Swap**:
A center drop that exchanges two complete Panes between their visual positions, including positions in different Pane Groups. Each Pane keeps its Current View and Navigation History. Split geometry stays fixed. Focus follows the dragged Pane.
_Avoid_: swap Views, swap histories

**Disposable Pane**:
A Pane whose only Navigation History entry is a blank Untitled Editor or an Ephemeral Terminal, with no retained Views. A blank Untitled Editor remains disposable after its text is added and then removed.
_Avoid_: void Pane, empty split

**Reopen Closed Pane**:
An action that restores the last closed Pane, including its Views and Navigation History. A restored Terminal revives its Terminal Session and resumes its saved Agent Session.

**Pane Move and Merge**:
An action that appends one Pane's complete Navigation History after another Pane's history, then removes the source Pane. The source Current View becomes current in the destination. A disposable destination contributes no placeholder entry.
_Avoid_: move View, merge tabs

**View**:
The content that a Pane can show, such as an Editor, File Tree, Terminal View, or Text Capture.
_Avoid_: Pane View, app, pane content

**Current View**:
The View that a Pane currently shows.
_Avoid_: Selected View, Active View, Open View

**Copy View**:
An action that duplicates the Current View in another Pane without copying Navigation History. The source View and Pane stay unchanged. A View that cannot provide an independent duplicate cannot be copied.
_Avoid_: copy Pane, copy Navigation History

**Move View**:
An action that transfers the Current View and its contiguous Navigation History region to another Pane. Separate regions stay in the source through an independent duplicate when possible. Separate regions are removed when the View cannot be duplicated. The source Pane shows another retained View or closes when no View remains.
_Avoid_: move Pane, move complete history

**Pane Detach**:
An action that moves one complete Pane from a multi-Pane Pane Group into its own Pane Group. The Pane keeps its Current View and Navigation History.
_Avoid_: move View to new tab, copy Pane

**View Suspension**:
The retention of a non-current View through Pane Navigation History without closing it. An Untitled Editor cannot be suspended.
_Avoid_: hidden tab, background tab

**Untitled Editor**:
An Editor showing an Untitled Buffer, kept in its Pane while it has content. A blank one permits replacement; closing unsaved content requires confirmation.
_Avoid_: scratch Editor, unnamed Editor

**Focused View**:
The Current View whose focus scope receives input, including input received by one of its Surface Focus Targets.
_Avoid_: Focused active view, globally active view

**Tab**:
An item representing one Pane. It shows the Pane's number if it has one, its Current View's name, and the View Icon or agent icon. The Project Sidebar shows Tabs under their Project. The Title Bar shows them only when the Project Sidebar is hidden or absent. The user can also keep Title Bar Tabs hidden.
_Avoid_: Pane Tab, file tab, buffer tab, View tab, Node tab

**File Tree**:
A Text View for viewing and editing files and directories beneath one selected root. Several File Trees can exist at the same time.
_Avoid_: file panel, singleton file tree

**Directory Merge**:
A File Tree action that combines directories when their edited rows target one path. Conflicting file targets prevent the action.
_Avoid_: folder overwrite

**Parent Directory Row**:
The first File Tree row, shown as `../`, which opens the parent directory in the same File Tree.
It represents the current directory for actions other than navigation; the previous directory remains expanded after navigation.
_Avoid_: up folder, parent link

**Enter Directory**:
A File Tree action that makes the selected directory the File Tree's displayed root without creating another View.
The action adds a Navigation Place to the current Pane.
_Avoid_: expand directory, open new File Tree

**Path Tree**:
A hierarchical presentation of a scoped set of file and directory paths, such as files changed by a Git revision.
_Avoid_: file list, mini File Tree

**Compacted Directory Chain**:
A Path Tree row that presents consecutive single-child directories as one slash-separated directory path. Its visible children are one hierarchy level below the compacted row regardless of how many directory names it contains.
_Avoid_: merged folder

**Project Paths Dialog**:
The Dialog that lists the Root Project and each Project Path, and changes their labels, Project Path Roles, and Read-only flags. It also adds and removes Project Paths.
_Avoid_: Project Paths View, external folder manager

**Read-only Project Path**:
A Project Path whose files the editor can show but cannot edit or save. The most specific Project Path decides whether a file is read-only. This does not change file permissions or prevent changes by other programs.

**File Types Dialog**:
The Dialog that lists the file types that Anvil can open from Windows. A checked type opens with this Anvil from "Open with" and from Windows Settings, where the user makes Anvil the default app.
_Avoid_: file associations, default app settings

**Release Update**:
A change from the running Anvil release to a newer published release. The user chooses when to install it and restart Anvil.

**Dialog**:
A modal card over the app for a task that needs more than a prompt, such as managing a list of settings. It holds keyboard focus until it closes. Each change applies at once.
_Avoid_: popup window, modal window

**File Tree Sort Mode**:
The user-facing ordering applied to File Tree entries. Folder entries remain grouped before file entries.
_Avoid_: filetree sorting

**Global Prompt Bar**:
The bottom-anchored, full-width prompt used for app-wide actions such as opening files, opening projects, renaming, and command entry.
_Avoid_: Command prompt, command bar

**Command Palette**:
The Fuzzy Searcher mode used to find and run curated Anvil commands available to its source View. A command can continue into another input mode when it needs an argument.
_Avoid_: Pane Command Bar, command prompt

**Context Menu**:
A small card of commands that opens beside the thing that a right-click hits, such as a row or a Tab. Over text, it opens at the pointer, or at the caret from the keyboard. It lists only the commands that can run at that place, each with its shortcut.
_Avoid_: right-click menu, popup menu

**Command Palette Usage**:
The number of times a command runs from the Command Palette. Runs from shortcuts or other sources do not count.
_Avoid_: command frequency

**Command Identifier**:
The raw Command Palette name of a command, written as `prefix:snake_case_action`. The prefix identifies the View, feature, or domain that owns the command. Commands without a more specific owner use `core`.
_Avoid_: command title, display name

**Command Keyword**:
An additional hidden search term that helps a Command Palette query match a Command Identifier.
_Avoid_: command alias, command title

**Alt Navigation**:
A mode that turns Alt chords into navigation keys in every Anvil Window, such as Alt+J into Ctrl+Left. It copies the user's AutoHotkey script for a PC without that script. It is off by default and stays on or off across launches.
_Avoid_: AHK mode, Alt mode

**View Icon**:
The icon shared by a View, its Tab, and Command Palette commands that use the same prefix. Standard Editors omit the icon from their Tabs. Markdown Live Preview shows the Markdown View Icon only in Live Preview mode.
_Avoid_: command icon, tab icon

**View Opener**:
A command that creates a View. Its Command Palette result adds a green plus badge to the View Icon.
_Avoid_: constructor command, open badge

**Fuzzy Searcher**:
The floating picker used for fuzzy navigation and search modes, such as files, projects, grep, symbols, and commands.
_Avoid_: fuzzy searcher popup

**Saved Screen**:
The Fuzzy Searcher rows that a query showed when the user last left it, with its selected row. The query opens on that screen again, also from the prompt history.
_Avoid_: saved position, scroll memory

**Navigation History Search**:
A Fuzzy Searcher mode for finding Navigation Places in its source Pane's Navigation History.
Activating a result restores that exact Navigation Place, including its View state.
_Avoid_: checkpoint search, bookmark search

**Bookmark**:
A retained file location in one Project, with an optional name. It remains available when its file or location is missing.
_Avoid_: checkpoint, Navigation Place

**Bookmark Search**:
A Fuzzy Searcher mode for finding Bookmarks in the Selected Project, including missing locations.
_Avoid_: bookmark history, Navigation History Search

**Passive File Preview**:
A read-only Fuzzy Searcher file view with no caret or Current Line Highlight. Search matches can remain highlighted.
_Avoid_: Generic preview, inactive Editor

**Interactive File Preview**:
A focused, read-only Fuzzy Searcher file view that supports caret movement and text selection.
_Avoid_: Normal preview, preview Editor

**File Picker**:
A temporary Fuzzy Searcher interface for selecting an existing file, folder, or either under fixed filters.
_Avoid_: Path Picker, path selector, Path Selection session

**Project File Search**:
A Fuzzy Searcher search for files and folders under loaded Project Paths. Files follow Project Search Scope. Empty folders appear. Ignored folder roots appear, but Project File Search does not enter them.
_Avoid_: fuzzy file searcher

**Project Folder Result**:
A Project File Search result for a folder. Activating it can show that folder in a File Tree.
_Avoid_: directory action, Project result

**Other Project Results**:
Project File Search and Text Search results from the other loaded Projects, including the lines of their Terminal Sessions. They follow the Selected Project's results, in one group for each Project under that Project's badge and name. Activating one selects its Project and opens the file or Terminal there. The Selected Project's results all come first. Each other group ends with a More row when its Project has more results. Dormant Projects give none.
_Avoid_: cross-Project results, global results

**Path Search**:
A Fuzzy Searcher search for recent Projects, folders, and files outside the current Project Search Scope.
_Avoid_: external mode, system search

**Exact Path Result**:
The first Fuzzy Searcher result when the entered path identifies an existing file or folder.
_Avoid_: direct path match, forced result

**Create Path Result**:
A first-position Fuzzy Searcher action that creates a missing explicit file or folder path.
_Avoid_: new path suggestion, create match

**Copy Feedback Highlight**:
A brief visual highlight marking the text most recently copied by the user.
_Avoid_: Copy flash, copy animation

**Terminal View**:
An interactive View connected to a running shell or terminal application.
Opening an unrelated View from a busy Terminal View creates another Pane Group.
An idle Terminal View can share a Pane's Navigation History with unrelated Views. A Terminal View that runs a Blank Pi counts as idle.
_Avoid_: Terminal panel, terminal buffer, console

**Blank Pi**:
A Pi at its prompt with no conversation, or a new Pi that Anvil started and that is not ready yet. Pi gets a conversation when it runs a turn or Anvil resumes a saved one, and loses it when its process ends. A Pi that Anvil did not see start, such as on an existing host, is not blank.

**Terminal Session**:
The running shell or terminal application behind a Terminal View. It belongs to one Project at a time and can keep running while no Terminal View shows it. Moving its Pane to another Project moves the Terminal Session there.
_Avoid_: PTY, terminal process, shell instance

**Ephemeral Terminal**:
A new Terminal View that has received no user input and has no running command. Shell startup output does not count as input.
Opening an unrelated View replaces it in the same Disposable Pane, closes its Terminal Session, and removes it from Navigation History.
Successful input ends this state, even if the user then deletes that input. Restored Terminal Sessions are not ephemeral.

**Anvil Agent**:
An Anvil Agent is an agent running inside Anvil.

**Anvil's MCP server**:
The one MCP endpoint of a user folder, opened by the Machine server. Anvil Agents and External Agents use it for all Projects of the Machine.
_Avoid_: control server, Project endpoint, MCP hub

**External Agent**:
An agent that runs outside Anvil's Terminal Sessions, such as Antigravity's agent, and talks with the user and Anvil Agents through Anvil's MCP server. Anvil assigns each registered conversation a name, unique in its Project, and one thread of messages on the Project's Machine.
_Avoid_: outside agent, remote agent, agy session

**Conversation**:
Anvil's own view of the Pi in a Terminal View, with its messages, a message box and Pi's status. It takes the place of the Terminal in the same Pane, and the user switches between the two.
_Avoid_: chat view, Pi view

**Project Chat**:
The readable record of what the user and the agents of one Project said to each other, kept on the Project's Machine. It holds User Messages, Agent Output, Answers and Agent Messages, but no tool calls, tool output or thinking.
_Avoid_: Project feed, chat feed, agent feed

**User Message**:
A message from the user to one agent: typed in its Terminal, including a steering message, or sent from Project Chat.
_Avoid_: prompt, human message

**Agent Output**:
Text that an agent writes on the way to an Answer, between its tool calls. Project Chat folds it into the Answer that follows.
_Avoid_: progress message, interim text, update

**Answer**:
The text with which an agent ends its turn.
_Avoid_: result, final answer, chat result

**Agent Message**:
A message from one agent to another: a task, a steering message or a reply.
_Avoid_: agent task, inter-agent message

**Agent Session**:
A coding agent's saved conversation, such as a Pi session. When a Terminal Session revives after its shell ended, it resumes the Agent Session that its agent had open.
_Avoid_: agent conversation, Pi session file

**Agent Name**:
A readable label, such as `brave-otter`, that Anvil derives from a Terminal Session's ID for agent communication. Two Terminal Sessions can have the same Agent Name.
_Avoid_: agent ID, nickname

**Agent Status**:
What a coding agent in a Terminal Session reports about itself: working, waiting for an answer, done, failed, or idle. While it works, it also reports its current step, such as thinking or running a command. The Project Sidebar shows the Agent Status on a second line of the agent's Tab. The status ends when the agent ends.
_Avoid_: agent state, program status, agent activity

**Anvil Integration**:
The connection that lets a coding agent work with Anvil's Projects, Panes and Terminal Sessions. A Snooze request refers to the agent's own Terminal Session unless the user names another target.

**Unread Result**:
An agent's done or failed Agent Status, or a terminal bell, that came after the user last looked at its Terminal Session. The user looks at a Terminal Session when its Tab is the active Tab of a Selected Project.
_Avoid_: notification, unseen result, badge

**Followed Session**:
A Pi session that the Companion follows with notifications: an ongoing notification shows its Agent Status, and an alert tells each new result or question. The user turns it on with Notify me.
_Avoid_: pinned session, watched session

**Attention Pill**:
A mark at the top or bottom edge of a Project Sidebar list. It counts the Terminals that need the user, such as an Unread Result or an agent that waits for an answer, in rows that the list's scroll hides past that edge. A click on it scrolls to the nearest of them.
_Avoid_: off-screen indicator, scroll badge

**Snooze**:
A time until which a Terminal's Pane is a Snoozed Pane. Until then, the Terminal Session needs nothing: its Unread Result, its agent's question, and its bell wait. Looking at it earlier does not end the Snooze; the user or an agent acting on request can remove it. At that time, the Pane returns to the work area and needs the user until the user looks at it, even when nothing else happened. The Project Sidebar then shows how long the Snooze was and when it ended, until the Terminal Session gets new work.
_Avoid_: Reminder, timer

**Wakeup**:
The time of day, on every day or chosen weekdays, at which a Tab Group's Snoozed Panes return. A Snooze until the group wakes ends at the next Wakeup. A Snooze with its own time ignores Wakeups. At the Wakeup, a Tab Group can also send a prompt to each of its Pis, except to one whose Snooze lasts longer.
_Avoid_: alarm, schedule, reminder

**Snoozed Pane**:
A Terminal's Pane with a Snooze. It leaves its Pane Group, and the Project Sidebar lists it in the Snoozed section at the end of its Tab Group or of its Project. The user can put Snoozed Panes of one Project together in a Pane Group there. Each keeps its own Snooze and leaves that group when it wakes before the others. A Snoozed Pane stays in its Tab Group and wakes there. Pane navigation and Pane numbers skip it, but Text Search still finds its Terminal.
_Avoid_: hidden Pane, held Pane

**Unloaded Terminal**:
A Terminal whose shell and agent Anvil ended to free memory, while its Pane, screen and Agent Session stay. Its Tab shows it asleep. It loads again when its Pane shows. A user unloads one Terminal or all Terminals of a Project; a Snoozed Pane's agent unloads when it stays idle.
_Avoid_: closed Terminal, dead Terminal, Dormant Terminal

**Terminal Text Capture**:
A Text Capture containing stable text from a Terminal View while that terminal continues to run.
_Avoid_: terminal buffer, copy mode

**Quick Command**:
A shell command assigned to one of the Project's key slots Z, X, and C and to one Terminal Session. It saves modified file-backed Buffers first. A disk conflict or save failure cancels the run. It can run with or without moving focus to that Terminal View. A busy Terminal Session does not receive it. The file locations in its latest output are the Project's remote Points of Interest.
_Avoid_: Command Slot, command preset, command macro, run configuration

**Text View Prompt Bar**:
A bottom-anchored prompt scoped to a specific Text View.
_Avoid_: DocView Prompt Bar, Buffer find bar, local prompt, find bar

**Title Bar**:
The top application bar containing native-looking window controls and application-level chrome.
_Avoid_: TitleView

**Status Bar**:
The bottom information bar that shows state, messages, tooltips, and context for the currently focused view.
_Avoid_: StatusView, bottom bar

**Navigation Boundary Feedback**:
A brief user-facing message shown when directional navigation reaches the boundary of its current scope.
_Avoid_: wraparound feedback, no-op warning

**Point of Interest / POI**:
A navigable target within a view, such as a Git change in an Editor or a file/line reference in a Terminal Text Capture. A Point of Interest may also be activatable.
_Avoid_: diff region, link, target

**Text Point of Interest / Text POI**:
A Point of Interest tied to a concrete text range that can be presented as link-like text, such as an underlined file-location reference in a Text Capture.
_Avoid_: link, text link

**Point of Interest Activation**:
The action taken for an activatable Point of Interest, such as opening the referenced file location.
_Avoid_: trigger, click action

**Point of Interest Preview**:
Supporting content shown for a selected Point of Interest without moving focus or opening its destination.

**Local POI Navigation**:
Navigation between Points of Interest in the focused View, with an optional preview but without explicit activation. Intermediate targets do not become Navigation Places.

**Remote POI Source**:
A collection explicitly available for POI navigation from other Views. Each Project has at most one current Remote POI Source.

**Remote POI Navigation**:
Navigation through the Project's current Remote POI Source, with activation in the current Pane and no source preview.

**Project Tool Window**:
A separate project-owned window for a large singleton tool that should stay available without taking over the main editing layout.
_Avoid_: popup, modal, detached panel

**Color Theme**:
A named set of colors for Anvil's interface and language text. The chosen Color Theme is global: every Project and the Project Sidebar show the same one, and a change in one Project reaches all of them.
_Avoid_: Color scheme

**Project Launcher**:
The Project's badge, name and buttons for opening Views and its folder, shown when no Pane Group or Project Board shows. A new Project starts here, and Simple Mode replaces Terminal and Pi with New File.
_Avoid_: start page, welcome screen, empty state

**Project Board**:
The overview of a Project's agent sessions, arranged by Tab Group, with unmerged work or an open Conversation beside them. It replaces the Project Launcher when a Pane has an agent, except in Simple Mode.
_Avoid_: dashboard, kanban

**Wallpaper**:
An optional image behind the content of an Anvil Window. None shows the window without an image.
_Avoid_: background image

**Theme Editor**:
A tool for changing a Color Theme's named colors and color rules while viewing the result.
_Avoid_: Runtime Theme Editor, Theme popup

**Git View**:
The family of top-level Git-related Views for a Project, including the Git Log, Commit Diff Views, File History Views, Directory History Views, and Combined Path History Views. It is not a visible container with nested tabs.
_Avoid_: Git popup, Git panel, Git tab container

**Git Log**:
A View for browsing commits from one selected Git repository and opening commit-focused Views.
A Project can have several independent Git Logs, each in its own Constrained Pane.
_Avoid_: commit browser, main Git View

**Selected Git Repository**:
The repository whose commits a Git Log currently displays.
_Avoid_: active repository, current repo

**Commit Diff View**:
A closable View listing files changed by a commit, commit range, or working-tree state against another Git state.
Its files form a Remote POI Source whose entries open separate comparisons.
_Avoid_: commit diff tab

**Commit Range Diff**:
The net changes from one continuous first-parent chain of selected commits, compared from the oldest commit's parent to the newest commit.
_Avoid_: multi-commit diff, combined patches

**File History View**:
A closable View showing revisions affecting one Project file or a selection within that file.
_Avoid_: file log, selection log

**Directory History View**:
A closable View showing revisions that affected paths beneath one Project directory.
_Avoid_: folder log, directory log

**Combined Path History View**:
A closable View showing revisions that affected any path in a selected set of Project files or directories.
_Avoid_: multi-file log, combined log

**Local Changes Revision**:
The newest revision in a File History View. It represents staged, unstaged, untracked, and unsaved Buffer changes.
_Avoid_: dirty revision, working copy snapshot

**Local Staged Changes**:
A Git Log row showing changes prepared for the next commit, compared with HEAD.

**Local Unstaged Changes**:
A Git Log row showing current files and Buffers compared with staged content, including untracked files.

**Commit Selected Files**:
A Git View action that commits selected files from Local Unstaged Changes. Other staged and unstaged files stay uncommitted.

**Amend Selected Files**:
A Git View action that amends the most recent commit with selected files from Local Unstaged Changes.
It starts with that commit's message. The user can edit it.

**Historical Buffer**:
A read-only Buffer containing file text from a past Git revision.
_Avoid_: Historical Document, snapshot buffer

**Diff View**:
A visual comparison of two text sources, shown side by side or through a Unified Diff.
Unified Diff is the default. Each Project retains its choice of layout for all Diff Views, independent of View width.
_Avoid_: diffviewer

**Diff Note**:
A note that an agent writes on a line or a range of lines of one side of a Diff View. The Diff View shows it in a card below the range's last line, in the look of a Footnote card. The noted lines stay visible when unchanged lines fold.
_Avoid_: comment, annotation, review comment

**Code Tour**:
An ordered selection of file ranges that explains related code. Each range can have a note. The reader moves between ranges, also across files, and can expand the code between them. A Code Tour shows editable source text, not a comparison.

**Unified Diff**:
A single text surface showing unchanged lines once, with removed lines before added lines in each change block.
It shows line numbers from both sources and permits selection and copying.
It edits one editable Diff Side, the new side unless only the old side is editable. Lines shown from the other Diff Side are read-only.

**Image Comparison View**:
A visual before-and-after comparison of two image revisions. It presents images directly instead of treating their bytes as text.
_Avoid_: image diff, binary Diff View

**Diff Side**:
One of the compared text sources in a Diff View. Side-by-side mode gives each Diff Side its own text surface.
A file-backed Diff Side uses the same Buffer as that file's Editors.
_Avoid_: diff pane, side view

**Diff Gap Row**:
An empty visual row that reduces a large vertical offset between corresponding content in two Diff Sides. It is not part of either Buffer.
_Avoid_: blank line, inserted line, spacer line

**Path Target**:
A filesystem path and optional source line that a focused View or selected row represents. Path-aware commands use this target.
_Avoid_: active file, current file

**Text Diff View**:
A View comparing arbitrary text selections or generated text, independent of whether the text came from Git.
_Avoid_: string comparison

**Blank Diff View**:
A Text Diff View with two initially blank, editable untitled Buffers for live arbitrary comparison.
_Avoid_: empty diff popup

**Clipboard Comparison**:
A Text Diff View with editable clipboard text on the left and the current file or selected file fragment on the right. A Project-file side remains connected to that file's Buffer.
_Avoid_: clipboard snapshot diff

**Machine**:
A computer that runs Anvil and that the user paired with their other devices. The phone is a Machine for the vault that it stores.
_Avoid_: Remote, host, server, node

**Pi Machine**:
The Machine whose Pi process runs an agent session. Usually it is the Project's Machine; with New Pi on X, it is Machine X.
_Avoid_: Agent host, brain, remote Pi

**Remote Tools**:
The tools that Anvil adds to a Pi whose Pi Machine is not the Project's Machine. They read and write files, run commands and search on the Project's Machine.
_Avoid_: Device Tools, routed tools

**Work Permission**:
A permission that a Machine gives a paired Machine, so that a Pi on that Pi Machine can use Remote Tools on it.
_Avoid_: Reverse pairing, reverse permission

**Reverse Dial**:
A connection that a Machine opens to a paired Machine that has its Work Permission, after which the paired Machine uses it as a Client.
_Avoid_: Tunnel, callback connection

**Guest**:
A PC that accepted an Invite, so that the helper can work on it. It gets no access to the helper's PC, and the access ends with the session.
_Avoid_: Visitor, client PC

**Invite**:
A one-time text that the helper sends to another person. When that person accepts it in Anvil, their PC becomes a Guest.
_Avoid_: Pairing code, share link

**Swarm**:
All of the user's paired Machines.
_Avoid_: Fleet, cluster

**Companion**:
The Anvil app for Android. Its name on the phone is Anvil.
_Avoid_: Mobile app, phone client

**Client**:
A desktop Anvil or a Companion that is connected to a Machine.
_Avoid_: Frontend, remote

**Controller**:
The one Client that drives a Terminal Session that several Clients show. It sets the session's size and sends its input.
_Avoid_: Owner, host

**Viewer**:
A Client that shows a Terminal Session that another Client drives.
_Avoid_: Observer, spectator
