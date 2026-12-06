class_name StudioContext
extends Node
## Shared state for the editor UI: the rig (output, universe, fixtures, cues),
## the current selection and the transport. Panels get a reference to this and
## listen to its signals instead of talking to each other directly.
##
## DMX protocol code stays in addons/lucky_dmx; this only wires it together.

signal fixtures_changed
signal selection_changed(fixture: DMXFixture)
## Two or more fixtures are picked together (box select), or none. The inspector
## then edits all of them at once.
signal group_changed
## A saved fixture group was added, renamed, deleted or its members changed.
signal groups_changed
## Ctrl+G made a group: the On stage panel opens its name field.
signal group_rename_requested(group: FixtureGroup)
## A panel (the On stage list) asks the stage view to select exactly these fixtures.
signal pick_requested(list: Array)
## A panel asks the stage view to delete whatever is selected (one fixture or a group).
signal delete_requested
## Ctrl+D: the stage view copies the selected fixtures and lets you place the copies.
signal duplicate_requested
## Ctrl+D copies are floating on the mouse (undo/redo wait until they are dropped).
var grabbing := false
## The saved colour swatches changed (the inspector's swatch row listens).
signal swatches_changed
## A fixture was moved or rotated on the stage (drag, gizmo or inspector).
signal fixture_moved(fixture: DMXFixture)
## Someone pressed F2 or double-clicked a fixture: the inspector focuses its name field.
signal rename_requested(fixture: DMXFixture)
## A structure piece (truss, corner box, base plate) was picked on the stage, or
## null when none is. The inspector shows its details.
signal piece_selection_changed(piece: StructurePiece)
## A piece was moved, turned or renamed from the inspector; the stage view
## collects the truss tubes again.
signal piece_moved(piece: StructurePiece)
signal transport_changed
signal blackout_changed(active: bool)
signal grand_master_changed(level: float)
signal workspace_changed(workspace: Workspace)
signal cues_changed
## A look was applied, saved, renamed or deleted (the shelf listens).
signal looks_changed
## A position was saved, updated, renamed or deleted (the shelf listens).
signal positions_changed
## Editing a look started or ended (`look` is null when it ended).
signal look_editing_changed(look: Look)
## The show on the timeline changed: a clip was added, removed or edited, or
## another song's show was loaded.
signal show_changed
## A clip on the timeline was selected (null = none).
signal clip_selected(clip: ShowClip)
signal song_changed(song: Song)
## The built-in fallback look started, changed tier or stopped (see
## fallback_show()). `tier_name` is empty when it stopped.
signal fallback_changed(tier_name: String)

## The song's first beat or phrase markers changed (timeline redraws on its own).
signal marks_changed
## The linked show should start: fired when a song starts playing from
## stopped or paused. The show player will listen to this once shows exist.
signal show_started(song: Song)

enum Workspace { STAGE, PROGRAM, LIVE }

const META_POSITION := &"stage_position" ## Vector3, the fixture's mounting point in the room
const META_BASIS := &"stage_basis" ## Basis; local -Y is where the beam points
## Your own name for a fixture ("Left wash"). The node name stays fixed
## ("Par 3") because recorded cues find fixtures by node path.
const META_LABEL := &"display_name"
const META_BODY := &"stage_body"
const META_PROFILE_LABEL := &"profile_label"

# The rig's nodes live in studio_context.tscn. The ArtNet node's target comes
# from Settings > DMX output (AppSettings.artnet_ip). Headless runs (tests) keep
# the scene's 127.0.0.1, so they never drive real lights by accident.
@onready var output: ArtNetOutput = $ArtNet
@onready var universe: DMXUniverse = $Universe1
@onready var rig: Node = $Rig ## parent of every DMXFixture
@onready var cue_stack: CueStack = $Cues
@onready var library: SongLibrary = $Songs
@onready var looks: LookLibrary = $Looks ## the Looks shelf
@onready var positions: PositionLibrary = $Positions ## the Positions shelf
@onready var groups: GroupLibrary = $Groups ## saved fixture groups
@onready var effects: EffectPresetLibrary = $Effects ## the Effects shelf
@onready var show_player: ShowPlayer = $ShowPlayer
@onready var music_player: AudioStreamPlayer = $Music
@onready var dj: DJSync = $DJSync ## follows the DJ software; off until a source is picked
@onready var shows: ShowManager = $Shows ## the show file: New, Open, Save, last show on launch

## Everything the Ctrl+K action search can run. Features register their own
## actions here (see ActionRegistry).
var actions := ActionRegistry.new()

var _tapper := TapTempo.new()

var song: Song ## the song loaded on the timeline, or null

var selected: DMXFixture
## Fixtures picked together (two or more, set by the stage view), else empty.
## Never alongside `selected`.
var selected_group: Array[DMXFixture] = []
## Colours kept for reuse (Colour > Swatches): click one to put it on every
## selected fixture. Saved to user://swatches.cfg.
var swatches: Array[Color] = []
var selected_piece: StructurePiece ## set by the stage view, never alongside `selected`
## The node holding every structure piece (the stage view sets it), so the
## inspector can tell what a piece is joined to.
var set_root: Node3D
## The truss tubes on stage (kept up to date by the stage view), for hanging
## fixtures from code.
var truss_pipes: Array[StageRoom.Pipe] = []
## The floor, wall and booth boxes fixtures stand on (also from the stage view),
## so the inspector can tell how a fixture is mounted.
var stage_surfaces: Array[StageRoom.Surface] = []
## The one undo history for the whole app (Ctrl+Z undo, Ctrl+R redo). Every
## edit goes through record() or one of the helpers below, so panels never
## keep their own.
var history := UndoRedo.new()

## Mirror mode for the stage (toolbar "Mirror"): fixtures and truss pieces are
## copied across a plane and kept in step. See StageSymmetry.
var symmetry := StageSymmetry.new()
## Opens on Stage so a first launch goes straight to building the rig.
var workspace: Workspace = Workspace.STAGE

# Transport
var bpm: float = 128.0
var playing: bool = false
var position_beats: float = 0.0
var length_beats: float = 256.0 ## 64 bars of 4/4 until a song sets the length
var song_title: String = ""
var show_name: String = "Untitled show"

var blackout: bool = false:
	set(value):
		blackout = value
		if universe:
			universe.blackout_held = value
		blackout_changed.emit(value)

## Scales every intensity output, 0 to 1 (the console's grand master).
var grand_master: float = 1.0:
	set(value):
		grand_master = clampf(value, 0.0, 1.0)
		if universe:
			universe.grand_master = grand_master
		grand_master_changed.emit(grand_master)

var _counters: Dictionary = {} ## short name -> last number used

const HISTORY_STEPS := 300


func _ready() -> void:
	history.max_steps = HISTORY_STEPS
	load_swatches()
	looks.persist = false # looks live in the show file
	looks.load_looks()
	shows.setup(self)
	shows.register_section(&"rig", func() -> Variant: return RigCodec.save(self),
		func(data: Variant) -> void: RigCodec.load_data(self, data), func() -> void: RigCodec.clear(self), 20)
	# Positions belong to the show (it has its own fixtures); effect presets stay global.
	shows.register_section(&"positions", positions.to_data, positions.from_data, positions.clear, 26)
	shows.register_section(&"cues", _cues_to_data, _cues_from_data, _cues_clear, 30)
	shows.register_section(&"looks", _looks_to_data, _looks_from_data, func() -> void: looks.set_looks([]), 25)
	shows.register_section(&"groups", groups.to_data,
		func(data: Variant) -> void: groups.load_data(data if data is Array else []),
		func() -> void: groups.load_data([]), 28)
	shows.register_section(&"stage", _stage_to_data, _stage_from_data, _stage_reset, 40)
	if DisplayServer.get_name() != "headless":
		output.target_ip = AppSettings.artnet_ip
	AppSettings.hub().changed.connect(_on_app_setting_changed)
	library.songs_changed.connect(_on_library_changed)
	looks.looks_changed.connect(looks_changed.emit)
	positions.positions_changed.connect(positions_changed.emit)
	library.song_updated.connect(_on_song_updated)

	groups.groups_changed.connect(groups_changed.emit)
	show_player.ctx = self
	fixtures_changed.connect(func() -> void: _fallback_dirty = true)

	music_player.finished.connect(_on_music_finished)
	dj.ctx = self
	library.songs_changed.connect(func() -> void:
		if dj.source and dj.matched == null:
			dj.rematch())


func _on_app_setting_changed(key: StringName) -> void:
	if key == &"artnet_ip":
		output.target_ip = AppSettings.artnet_ip


func _process(delta: float) -> void:
	if dj and dj.is_following():
		_follow_dj()
		return
	if not playing:
		return
	if song and music_player.playing:
		# The audio clock is the master: lights follow the music, not the frame rate.
		var t := music_player.get_playback_position() + AudioServer.get_time_since_last_mix() - AudioServer.get_output_latency()
		position_beats = clampf(seconds_to_beats(t), 0.0, length_beats)
	else:
		position_beats += delta * bpm / 60.0
		if position_beats >= length_beats:
			position_beats = 0.0
	transport_changed.emit()


## While DJ sync is on, the DJ's deck is the clock: their play/pause is our
## play/pause and their playhead is our playhead. We play no audio.
func _follow_dj() -> void:
	var src := dj.source
	# A track that isn't in the library has no song or show; the fallback look
	# keeps the lights going on the DJ's clock until a known track starts.
	var unknown := song == null and src.track != null and AppSettings.fallback_looks
	var now_playing := src.playing and (song != null or unknown)
	if now_playing and not playing and song:
		show_started.emit(song)
	var changed := now_playing != playing
	playing = now_playing
	if song:
		var beats := clampf(seconds_to_beats(dj.position_seconds()), 0.0, length_beats)
		changed = changed or not is_equal_approx(beats, position_beats)
		position_beats = beats
	elif unknown:
		# No library song to give the tempo: use what the DJ software says the
		# track's own tempo is, and the DJ's position runs at the pitched speed.
		if src.track.bpm > 0.0:
			bpm = clampf(src.track.bpm, 40.0, 220.0)
		var beats := fposmod(seconds_to_beats(dj.position_seconds()), length_beats)
		changed = changed or not is_equal_approx(beats, position_beats)
		position_beats = beats
	if changed:
		transport_changed.emit()


# ---------------------------------------------------------------- fixtures

## Ask the stage view and panels to act. Callers use these rather than
## emitting the signals themselves, so the context is the one place that raises them.
func request_group_rename(group: FixtureGroup) -> void:
	group_rename_requested.emit(group)


func request_delete() -> void:
	delete_requested.emit()


func request_duplicate() -> void:
	duplicate_requested.emit()


func fixtures() -> Array[DMXFixture]:
	var list: Array[DMXFixture] = []
	for child in rig.get_children():
		if child is DMXFixture:
			list.append(child)
	return list


func add_fixture(entry: FixtureCatalog.Entry, stage_position: Vector3, stage_basis: Basis = Basis.IDENTITY) -> DMXFixture:
	var xf := Transform3D(stage_basis, stage_position)
	if not symmetry.active() or symmetry.on_plane(xf):
		return _add_fixture_one(entry, stage_position, stage_basis)
	# Mirror mode: the twin goes down with it, as one undo step.
	var flip := symmetry.default_flip(xf)
	var twin_xf := symmetry.mirror_transform(xf, flip)
	begin_step("Add mirrored fixtures")
	var fx := _add_fixture_one(entry, stage_position, stage_basis)
	var twin := _add_fixture_one(entry, twin_xf.origin, twin_xf.basis)
	end_step()
	StageSymmetry.link(fx, twin, flip)
	select(fx)
	return fx


func _add_fixture_one(entry: FixtureCatalog.Entry, stage_position: Vector3, stage_basis: Basis) -> DMXFixture:
	var count := entry.profile.channels.size()
	var fx := DMXFixture.new()
	_counters[entry.short_name] = int(_counters.get(entry.short_name, 0)) + 1
	fx.name = "%s %d" % [entry.short_name, _counters[entry.short_name]]
	fx.profile = entry.profile
	fx.universe = universe
	fx.start_address = next_free_address(count)
	fx.set_meta(META_POSITION, stage_position)
	fx.set_meta(META_BASIS, stage_basis)
	fx.set_meta(META_BODY, entry.body)
	fx.set_meta(META_PROFILE_LABEL, entry.profile.fixture_name)
	rig.add_child(fx)
	fixtures_changed.emit()
	select(fx)
	var index := fx.get_index()
	record_added("Add fixture", fx, _attach_fixture.bind(fx, index), _detach_fixture.bind(fx))
	return fx


## Take a fixture off the stage. Undo puts it back where it was in the rig
## (same patch, look and name), so recorded cues still find it.
func remove_fixture(fx: DMXFixture) -> void:
	if fx == null or fx.get_parent() != rig:
		return
	var twin := StageSymmetry.partner_of(fx) if symmetry.active() else null
	if twin != null and twin.get_parent() == rig:
		var pair: Array = [fx, twin]
		pair.sort_custom(func(a: Node, b: Node) -> bool: return a.get_index() < b.get_index())
		var indices: Array = pair.map(func(n: Node) -> int: return n.get_index())
		record_removed_all("Remove mirrored fixtures", pair, attach_fixtures.bind(pair, indices), detach_fixtures.bind(pair))
		return
	record_removed("Remove fixture", fx, _attach_fixture.bind(fx, fx.get_index()), _detach_fixture.bind(fx))


## Copy `list` (rig order): same profile, look, mounting and body, each patched
## to the next free address, named "Par 4" after "Par 3". Copies are not linked
## to any mirror twin. Not recorded in the history: the caller does that once
## the copies are placed.
func duplicate_fixtures(list: Array) -> Array[DMXFixture]:
	var sources: Array[DMXFixture] = []
	for o: Object in list:
		if o is DMXFixture and (o as DMXFixture).get_parent() == rig:
			sources.append(o)
	sources.sort_custom(func(a: DMXFixture, b: DMXFixture) -> bool: return a.get_index() < b.get_index())
	var copies: Array[DMXFixture] = []
	for src in sources:
		var fx := DMXFixture.new()
		fx.name = _next_name(String(src.name))
		fx.profile = src.profile
		fx.universe = universe
		fx.start_address = next_free_address(src.profile.channels.size())
		fx.dimmer = src.dimmer
		fx.color = src.color
		fx.white = src.white
		fx.amber = src.amber
		fx.uv = src.uv
		fx.strobe = src.strobe
		fx.pan = src.pan
		fx.tilt = src.tilt
		for key: StringName in [META_POSITION, META_BASIS, META_BODY, META_PROFILE_LABEL]:
			if src.has_meta(key):
				fx.set_meta(key, src.get_meta(key))
		if src.has_meta(META_LABEL):
			fx.set_meta(META_LABEL, _next_name(String(src.get_meta(META_LABEL))))
		rig.add_child(fx)
		copies.append(fx)
	if not copies.is_empty():
		fixtures_changed.emit()
	return copies


## "Par 3" -> "Par 4" (the first number not used by another fixture's name or label).
func _next_name(base_name: String) -> String:
	var rx := RegEx.create_from_string("\\s*\\d+$")
	var stem := rx.sub(base_name, "").strip_edges()
	if stem.is_empty():
		stem = base_name
	var taken := {}
	for fx in fixtures():
		taken[String(fx.name)] = true
		taken[display_name(fx)] = true
	var n := 2
	while taken.has("%s %d" % [stem, n]):
		n += 1
	return "%s %d" % [stem, n]


func _attach_fixture(fx: Object, index: int) -> void:
	if not is_instance_valid(fx) or (fx as Node).get_parent() != null:
		return
	rig.add_child(fx as Node)
	rig.move_child(fx as Node, mini(index, rig.get_child_count() - 1))
	fixtures_changed.emit()
	select(fx as DMXFixture)


func _detach_fixture(fx: Object) -> void:
	if not is_instance_valid(fx) or (fx as Node).get_parent() != rig:
		return
	if selected == fx:
		select(null)
	rig.remove_child(fx as Node)
	_clear_universe()
	fixtures_changed.emit()


## For a group delete (StageView): take these fixtures off, or put them back
## at `indices` (their places in the rig, in rising order, as before removal).
func detach_fixtures(list: Array) -> void:
	for fx: Object in list:
		_detach_fixture(fx)


func attach_fixtures(list: Array, indices: Array) -> void:
	for i in list.size():
		_attach_fixture(list[i], int(indices[i]))


func select(fx: DMXFixture) -> void:
	if fx and selected_clip:
		select_clip(null) # picking a fixture puts it back in the inspector
	if selected == fx:
		return
	selected = fx
	selection_changed.emit(fx)


## Set the group of fixtures picked together (the stage view calls this).
func set_group(list: Array) -> void:
	var fresh: Array[DMXFixture] = []
	if list.size() >= 2:
		for o: Object in list:
			if o is DMXFixture:
				fresh.append(o as DMXFixture)
	if fresh.size() < 2:
		fresh.clear()
	if fresh == selected_group:
		return
	selected_group = fresh
	group_changed.emit()


## Select exactly these fixtures (none, one or several), on the stage and in the panels.
func pick(list: Array) -> void:
	pick_requested.emit(list)


func select_piece(piece: StructurePiece) -> void:
	if piece and selected_clip:
		select_clip(null)
	if selected_piece == piece:
		return
	selected_piece = piece
	piece_selection_changed.emit(piece)


## Every structure piece on stage.
func structure_pieces() -> Array[StructurePiece]:
	var list: Array[StructurePiece] = []
	if set_root:
		for c in set_root.get_children():
			if c is StructurePiece and not c.is_queued_for_deletion():
				list.append(c)
	return list


## The name shown for a piece: your own name if you gave one, else its type.
static func piece_name(piece: StructurePiece) -> String:
	return String(piece.get_meta(META_LABEL, piece.display_name))


## Give a piece your own name. An empty name goes back to its type ("Truss 2 m").
func rename_piece(piece: StructurePiece, new_name: String) -> void:
	var clean := new_name.strip_edges()
	if clean == piece.display_name:
		clean = ""
	var old := String(piece.get_meta(META_LABEL, ""))
	if clean == old:
		return
	record("Rename structure piece", _apply_piece_label.bind(piece, clean), _apply_piece_label.bind(piece, old), true)


func _apply_piece_label(piece: Object, label: String) -> void:
	if not is_instance_valid(piece):
		return
	if label.is_empty():
		piece.remove_meta(META_LABEL)
	else:
		piece.set_meta(META_LABEL, label)
	piece_moved.emit(piece)


## Put a piece at `xform` (typed in the inspector), with undo. Quick repeated
## nudges merge into one step.
func place_piece(piece: StructurePiece, xform: Transform3D) -> void:
	var before := piece.global_transform
	if xform.is_equal_approx(before):
		return
	record("Move structure piece", _restore_piece.bind(piece, xform), _restore_piece.bind(piece, before),
		true, _merge_key(piece, "place"))


func _restore_piece(piece: Object, xform: Transform3D) -> void:
	if is_instance_valid(piece) and (piece as Node).is_inside_tree():
		(piece as StructurePiece).global_transform = xform
		piece_moved.emit(piece as StructurePiece)


func move_fixture(fx: DMXFixture, xform: Transform3D) -> void:
	fx.set_meta(META_POSITION, xform.origin)
	fx.set_meta(META_BASIS, xform.basis.orthonormalized())
	fixture_moved.emit(fx)
	var twin := StageSymmetry.partner_of(fx) if symmetry.active() else null
	if twin is DMXFixture:
		symmetry.suspended = true # the twin moving must not drag this one back
		move_fixture(twin as DMXFixture, symmetry.twin_transform(fx, xform))
		symmetry.suspended = false


## Remember a finished drag of `fx` from `before` to where it is now, so it
## can be undone. A click that didn't move it records nothing. With `merge`,
## quick repeated nudges (typing in the inspector's boxes, holding an arrow)
## become one step.
func record_move(fx: DMXFixture, before: Transform3D, action: String, merge := false) -> void:
	var after := fixture_transform(fx)
	if after.is_equal_approx(before):
		return
	var twin := StageSymmetry.partner_of(fx) if symmetry.active() else null
	if twin == null:
		record(action, _restore_placement.bind(fx, after), _restore_placement.bind(fx, before),
			false, _merge_key(fx, "place") if merge else "")
		return
	# Mirror mode: the twin's move is part of the same step.
	if merge:
		history.create_action("%s [%s]" % [action, _merge_key(fx, "place")], UndoRedo.MERGE_ENDS)
	else:
		history.create_action(action)
	history.add_do_method(_restore_placement.bind(fx, after))
	history.add_undo_method(_restore_placement.bind(fx, before))
	history.add_do_method(_restore_placement.bind(twin, symmetry.twin_transform(fx, after)))
	history.add_undo_method(_restore_placement.bind(twin, symmetry.twin_transform(fx, before)))
	history.commit_action(false)


func _restore_placement(fx: Object, xform: Transform3D) -> void:
	if is_instance_valid(fx) and (fx as Node).is_inside_tree():
		move_fixture(fx as DMXFixture, xform)


## Set a look property (dimmer, color, white, strobe, pan, tilt...) as one
## undo step. Quick repeats on the same fixture and property (the mouse wheel
## on a slider, a box's arrows) merge into a single step.
func set_fixture_value(fx: DMXFixture, prop: StringName, value: Variant) -> void:
	var before: Variant = fx.get(prop)
	fx.set(prop, value)
	record_fixture_value(fx, prop, before, true)


## The property was already changed (by dragging a slider or the colour
## picker): store the change from `before` to its value now as one step.
func record_fixture_value(fx: DMXFixture, prop: StringName, before: Variant, merge := false) -> void:
	var after: Variant = fx.get(prop)
	if after == before:
		return
	record("Change %s" % prop, _apply_value.bind(fx, prop, after), _apply_value.bind(fx, prop, before),
		false, _merge_key(fx, prop) if merge else "")


func _apply_value(fx: Object, prop: StringName, value: Variant) -> void:
	if is_instance_valid(fx):
		fx.set(prop, value)


## Set one look property on several fixtures as one undo step. Quick repeats
## on the same fixtures and property merge, as for a single fixture.
func set_fixtures_value(list: Array, prop: StringName, value: Variant) -> void:
	var befores: Array = []
	for fx: DMXFixture in list:
		befores.append(fx.get(prop))
		fx.set(prop, value)
	record_fixtures_values(list, prop, befores, true)


## The property was already changed on all of `list` (a slider drag, the
## colour picker): store the change from `befores` (one value per fixture) as
## one step.
func record_fixtures_values(list: Array, prop: StringName, befores: Array, merge := false) -> void:
	if list.size() == 1:
		record_fixture_value(list[0] as DMXFixture, prop, befores[0], merge)
		return
	var fixtures_: Array = list.duplicate()
	var afters: Array = []
	var changed := false
	var ids := PackedInt64Array()
	for i in fixtures_.size():
		var fx := fixtures_[i] as DMXFixture
		afters.append(fx.get(prop))
		ids.append(fx.get_instance_id())
		changed = changed or afters[i] != befores[i]
	if not changed:
		return
	record("Change %s" % prop, _apply_values.bind(fixtures_, prop, afters), _apply_values.bind(fixtures_, prop, befores.duplicate()),
		false, "%d:%s" % [hash(ids), prop] if merge else "")


func _apply_values(list: Array, prop: StringName, values: Array) -> void:
	for i in list.size():
		_apply_value(list[i], prop, values[i])


# ---------------------------------------------------------------- copy / paste look

## The look copied with Ctrl+C: property name -> value (see DMXFixture.capture()).
## Empty until something is copied.
var look_clipboard: Dictionary = {}


## Remember `fx`'s look (dimmer, colour, pan/tilt...) for pasting. Only the
## properties its profile actually has are kept, so a par's unused pan/tilt
## never travels along.
func copy_look(fx: DMXFixture) -> bool:
	if fx == null:
		return false
	var all := fx.capture()
	look_clipboard.clear()
	for prop: String in all:
		if look_property_supported(prop, fx):
			look_clipboard[prop] = all[prop]
	return not look_clipboard.is_empty()


## Does this fixture have what it takes to show `prop`? Matching is by
## channel name, so a look copied from a moving head pastes onto a par as just
## its colour and dimmer.
static func look_property_supported(prop: String, fx: DMXFixture) -> bool:
	if fx == null or fx.profile == null:
		return false
	var pr := fx.profile
	match prop:
		"dimmer": # fixtures without a dimmer channel dim their colour instead
			return pr.has_channel("dimmer") or EffectTemplates.supports("pulse", fx)
		"color":
			return pr.has_channel("red") or pr.has_channel("green") or pr.has_channel("blue")
		_:
			return pr.has_channel(prop)


## Put the copied look on every fixture in `targets`, as one undo step. Only
## properties a target supports are set. Returns how many fixtures changed.
func paste_look(targets: Array) -> int:
	if look_clipboard.is_empty():
		return 0
	var fixtures_: Array = []
	var befores: Array = []
	var afters: Array = []
	for fx: DMXFixture in targets:
		var before := {}
		var after := {}
		for prop: String in look_clipboard:
			if look_property_supported(prop, fx):
				before[prop] = fx.get(prop)
				after[prop] = look_clipboard[prop]
		if before != after:
			fixtures_.append(fx)
			befores.append(before)
			afters.append(after)
	if fixtures_.is_empty():
		return 0
	record("Paste look", _apply_look_props.bind(fixtures_, afters), _apply_look_props.bind(fixtures_, befores), true)
	return fixtures_.size()


func _apply_look_props(list: Array, values: Array) -> void:
	for i in list.size():
		for prop: String in values[i]:
			_apply_value(list[i], prop, values[i][prop])


# ---------------------------------------------------------------- colour swatches

const SWATCH_FILE := "user://swatches.cfg"
const OLD_DEFAULT_RED := Color("ff2d2d")
const DEFAULT_SWATCHES: Array[Color] = [
	Color.WHITE, Color.RED, Color("ff8a1f"), Color("ffd21f"),
	Color("2dff5a"), Color("1fe0ff"), Color("2d5bff"), Color("b02dff"), Color("ff2dac"),
]


func load_swatches() -> void:
	swatches = DEFAULT_SWATCHES.duplicate()
	var cfg := ConfigFile.new()
	if cfg.load(SWATCH_FILE) == OK:
		swatches.clear()
		for html: String in cfg.get_value("swatches", "colours", PackedStringArray()):
			var c := Color.html(html)
			# The old default red (#ff2d2d) was not pure red; upgrade saved copies.
			if c.is_equal_approx(OLD_DEFAULT_RED):
				c = Color.RED
			swatches.append(c)
	swatches_changed.emit()


## Keep a colour for reuse (ignored if it is already there).
func add_swatch(c: Color) -> void:
	c.a = 1.0
	for s in swatches:
		if s.is_equal_approx(c):
			return
	swatches.append(c)
	_save_swatches()


func remove_swatch(index: int) -> void:
	if index >= 0 and index < swatches.size():
		swatches.remove_at(index)
		_save_swatches()


func _save_swatches() -> void:
	var list := PackedStringArray()
	for c in swatches:
		list.append(c.to_html(false))
	var cfg := ConfigFile.new()
	cfg.set_value("swatches", "colours", list)
	cfg.save(SWATCH_FILE)
	swatches_changed.emit()


## Re-patch a fixture to a new start address, with undo.
func set_address(fx: DMXFixture, address: int) -> void:
	if fx.start_address == address:
		return
	record("Patch fixture", _apply_address.bind(fx, address), _apply_address.bind(fx, fx.start_address),
		true, _merge_key(fx, "address"))


## Switch a placed fixture to another channel mode of the same model, with
## undo. Position, name and start address stay; only the channel footprint
## changes, so it may now overlap a neighbour (the DMX tab and Inspector flag it).
func set_mode(fx: DMXFixture, mode: FixtureProfile) -> void:
	if fx == null or mode == null or fx.profile == mode:
		return
	record("Change channel mode", _apply_mode.bind(fx, mode), _apply_mode.bind(fx, fx.profile), true)


func _apply_mode(fx: Object, mode: FixtureProfile) -> void:
	if not is_instance_valid(fx):
		return
	var f := fx as DMXFixture
	f.profile = mode
	f.set_meta(META_PROFILE_LABEL, mode.fixture_name)
	_clear_universe()
	fixtures_changed.emit()


func _apply_address(fx: Object, address: int) -> void:
	if is_instance_valid(fx):
		(fx as DMXFixture).start_address = address
		_clear_universe()
		fixtures_changed.emit()


# ---------------------------------------------------------------- undo / redo

## Add a step to the undo history. `do_call` redoes it and `undo_call` undoes
## it; with `execute` false the change has already happened. Steps with the
## same non-empty `merge_key` less than a moment apart become one step.
func record(action: String, do_call: Callable, undo_call: Callable, execute := false, merge_key := "") -> void:
	if merge_key.is_empty():
		history.create_action(action)
	else:
		# UndoRedo merges same-named MERGE_ENDS actions made within 800 ms, keeping
		# the first undo and the last do. The key keeps fixtures/properties apart.
		history.create_action("%s [%s]" % [action, merge_key], UndoRedo.MERGE_ENDS)
	history.add_do_method(do_call)
	history.add_undo_method(undo_call)
	history.commit_action(execute)


## `obj` was just added (and is attached now). Undo calls `detach`, redo `attach`.
## The history keeps `obj` alive while it is detached and frees it once the
## step can't be redone any more.
func record_added(action: String, obj: Object, attach: Callable, detach: Callable) -> void:
	history.create_action(action)
	history.add_do_method(attach)
	history.add_undo_method(detach)
	history.add_do_reference(obj)
	history.commit_action(false)


## Like record_added, for several things added together (a mirrored pair).
func record_added_all(action: String, objs: Array, attach: Callable, detach: Callable) -> void:
	history.create_action(action)
	history.add_do_method(attach)
	history.add_undo_method(detach)
	for obj: Object in objs:
		history.add_do_reference(obj)
	history.commit_action(false)


## Remove `obj` now by calling `detach`; undo calls `attach`. The history keeps
## `obj` alive until the step falls off the end of the history.
func record_removed(action: String, obj: Object, attach: Callable, detach: Callable) -> void:
	history.create_action(action)
	history.add_do_method(detach)
	history.add_undo_method(attach)
	history.add_undo_reference(obj)
	history.commit_action()


## Like record_removed, for several things taken away together (a box
## selection deleted at once): `detach` removes them all now, undo calls
## `attach`, and the history keeps every one of them alive meanwhile.
func record_removed_all(action: String, objs: Array, attach: Callable, detach: Callable) -> void:
	history.create_action(action)
	history.add_do_method(detach)
	history.add_undo_method(attach)
	for obj: Object in objs:
		history.add_undo_reference(obj)
	history.commit_action()


## Several edits as one undo step: everything recorded between begin_step() and
## end_step() is undone together (e.g. loading the demo rig).
func begin_step(action: String) -> void:
	history.create_action(action)


func end_step() -> void:
	history.commit_action(false)


func undo() -> bool:
	if grabbing or history.is_committing_action():
		return false
	return history.undo()


func redo() -> bool:
	if grabbing or history.is_committing_action():
		return false
	return history.redo()


func _merge_key(obj: Object, what: String) -> String:
	return "%d:%s" % [obj.get_instance_id(), what]


func _notification(what: int) -> void:
	if what == NOTIFICATION_PREDELETE and history:
		history.free()


## Front bottom bars of the two default trusses (stage_room.tscn's Set).
const FRONT_TRUSS_TUBE := Vector3(0, 3.536, 0.621)
const BACK_TRUSS_TUBE := Vector3(0, 3.536, -0.679)


## Add a fixture clamped onto the truss tube nearest `near`, with the middle of
## its clamps as close to `near` as the tube allows. With no truss on stage it
## just hangs at `near`.
func hang_fixture(entry: FixtureCatalog.Entry, near: Vector3) -> DMXFixture:
	var pipe := StageRoom.pipe_near(truss_pipes, near)
	if pipe == null:
		return add_fixture(entry, near)
	var mounts := StageFixture3D.mounts_of(StageFixture3D.scene_path(entry.body, entry.profile.fixture_name))
	var xf := StageRoom.hang(pipe, pipe.along_of(near), mounts, pipe.face_for(near - pipe.point(pipe.along_of(near))))
	return add_fixture(entry, xf.origin, xf.basis)


## Where a fixture sits on the stage and which way it faces.
static func fixture_transform(fx: DMXFixture) -> Transform3D:
	var b: Basis = fx.get_meta(META_BASIS, Basis.IDENTITY)
	var p: Vector3 = fx.get_meta(META_POSITION, Vector3.ZERO)
	return Transform3D(b, p)


## The name shown everywhere in the UI: your own name if you gave one.
static func display_name(fx: DMXFixture) -> String:
	return String(fx.get_meta(META_LABEL, fx.name))


## Give a fixture your own name. An empty name goes back to "Par 3" style.
func rename_fixture(fx: DMXFixture, new_name: String) -> void:
	if fx == null:
		return
	var clean := new_name.strip_edges()
	if clean == String(fx.name):
		clean = ""
	var old := String(fx.get_meta(META_LABEL, ""))
	if clean == old:
		return
	record("Rename fixture", _apply_label.bind(fx, clean), _apply_label.bind(fx, old), true)


func _apply_label(fx: Object, label: String) -> void:
	if not is_instance_valid(fx):
		return
	if label.is_empty():
		fx.remove_meta(META_LABEL)
	else:
		fx.set_meta(META_LABEL, label)
	fixtures_changed.emit()


func request_rename(fx: DMXFixture) -> void:
	if fx:
		select(fx)
		rename_requested.emit(fx)


## First address with `count` free channels in a row (1-based), or 1 if full.
func next_free_address(count: int) -> int:
	var used := PackedByteArray()
	used.resize(513)
	for fx in fixtures():
		for i in fx.profile.channels.size():
			var a := fx.start_address + i
			if a <= 512:
				used[a] = 1
	var run := 0
	for a in range(1, 513):
		run = 0 if used[a] else run + 1
		if run == count:
			return a - count + 1
	return 1


## Move every fixture that clashes with an earlier one (or runs past 512) to
## the first free gap. Fixtures that were fine stay exactly where they are.
## One undo step. Returns how many were moved.
func fix_overlaps() -> int:
	var used := PackedByteArray()
	used.resize(513)
	var movers: Array[DMXFixture] = []
	for fx in fixtures():
		var count := fx.profile.channels.size()
		var clash := fx.start_address < 1 or fx.start_address + count - 1 > 512
		for i in count:
			if not clash and used[fx.start_address + i]:
				clash = true
		if clash:
			movers.append(fx)
		else:
			for i in count:
				used[fx.start_address + i] = 1
	if movers.is_empty():
		return 0
	begin_step("Fix DMX overlaps")
	for fx in movers:
		var count := fx.profile.channels.size()
		var at := _free_run(used, count)
		for i in count:
			if at + i <= 512:
				used[at + i] = 1
		_patch_in_step(fx, at)
	end_step()
	return movers.size()


## Line every fixture up one after another from channel 1, in rig order, with
## no gaps. One undo step.
func pack_addresses() -> void:
	begin_step("Pack DMX addresses")
	var at := 1
	for fx in fixtures():
		_patch_in_step(fx, at)
		at += fx.profile.channels.size()
	end_step()


func _patch_in_step(fx: DMXFixture, address: int) -> void:
	if fx.start_address == address:
		return
	history.add_do_method(_apply_address.bind(fx, address))
	history.add_undo_method(_apply_address.bind(fx, fx.start_address))
	_apply_address(fx, address)


## First `count` free addresses in a row in `used` (1-based), or 1 if none.
static func _free_run(used: PackedByteArray, count: int) -> int:
	var run := 0
	for a in range(1, 513):
		run = 0 if used[a] else run + 1
		if run == count:
			return a - count + 1
	return 1


## "Par 1 · red" for a channel, or "" if nothing is patched there.
func channel_owner(address: int) -> String:
	for fx in fixtures():
		var i := address - fx.start_address
		if i >= 0 and i < fx.profile.channels.size():
			return "%s · %s" % [display_name(fx), fx.profile.channels[i]]
	return ""


func patched_channel_count() -> int:
	var n := 0
	for fx in fixtures():
		n += fx.profile.channels.size()
	return n


func _clear_universe() -> void:
	# Fixtures rewrite their own channels every frame; this clears the rest.
	universe.data.fill(0)


# ---------------------------------------------------------------- transport

## True while the DJ's software drives the transport (local play/seek are off).
func following_dj() -> bool:
	return dj != null and dj.is_following()


func toggle_play() -> void:
	if following_dj():
		return
	playing = not playing
	if song:
		if playing:
			if position_beats >= length_beats:
				position_beats = 0.0
			music_player.play(beats_to_seconds(position_beats))
			show_started.emit(song)
		else:
			music_player.stop() # position_beats keeps where we paused
	transport_changed.emit()


func stop() -> void:
	if following_dj():
		return
	playing = false
	position_beats = 0.0
	music_player.stop()
	transport_changed.emit()


func seek(beats: float) -> void:
	if following_dj():
		return
	position_beats = clampf(beats, 0.0, length_beats)
	if song and music_player.playing:
		music_player.seek(beats_to_seconds(position_beats))
	transport_changed.emit()


func set_bpm(value: float) -> void:
	var seconds := beats_to_seconds(position_beats)
	bpm = clampf(value, 40.0, 220.0)
	if song:
		# Same moment in the song, new grid. The song remembers its tempo.
		position_beats = seconds_to_beats(seconds)
		length_beats = seconds_to_beats(song.duration)
		if not is_equal_approx(song.bpm, bpm):
			song.bpm = bpm
			library.update(song)
	transport_changed.emit()


## One tap of the tap-tempo button / key. Two or more taps in a row set the
## tempo, which drives every effect and chase. Ignored while following the DJ,
## whose software owns the tempo.
func tap_tempo() -> void:
	if following_dj():
		return
	var value := _tapper.tap(Time.get_ticks_msec() / 1000.0)
	if value > 0.0:
		set_bpm(value)


func beats_to_seconds(beats: float) -> float:
	return beats * 60.0 / bpm


func seconds_to_beats(seconds: float) -> float:
	return seconds * bpm / 60.0


# ------------------------------------------- beat grid alignment & phrases

## Where bar 1 starts, in timeline beats (0 when the first beat is at the start).
func first_beat_beats() -> float:
	return seconds_to_beats(song.beat_offset) if song else 0.0


## Move the beat grid so bar 1 starts at `seconds` in the audio.
## `by_hand` false is for the automatic guess, which must not count as yours.
func set_beat_offset(seconds: float, by_hand := true) -> void:
	if song == null or following_dj():
		return
	var before := song.marks_state()
	var after := before.duplicate(true)
	after.beat_offset = clampf(seconds, 0.0, maxf(0.0, song.duration))
	after.beat_offset_set = by_hand
	_record_marks("Align beat grid", song, before, after)


## Guess the first beat from the waveform and tempo (needs both). Undoable.
func guess_first_beat() -> void:
	if song == null:
		return
	var t := BeatGrid.estimate_first_beat(song.peaks, Song.PEAKS_PER_SECOND, song.bpm)
	if t >= 0.0:
		set_beat_offset(t, false)


## Put the first beat under the playhead (the usual way: play, hear the first
## kick, pause, press the button).
func set_first_beat_here() -> void:
	set_beat_offset(beats_to_seconds(position_beats))


## Shift the grid by a few milliseconds for fine tuning.
func nudge_beat_offset(delta_seconds: float) -> void:
	if song:
		set_beat_offset(song.beat_offset + delta_seconds)


## Add a phrase starting at `seconds`. Returns it, or {} with no song.
func add_phrase(seconds: float, phrase_name: String) -> Dictionary:
	if song == null:
		return {}
	var before := song.marks_state()
	var after := before.duplicate(true)
	var phrase := {"time": maxf(0.0, seconds), "name": phrase_name}
	after.phrases.append(phrase)
	_record_marks("Add phrase", song, before, after)
	return phrase


func remove_phrase(index: int) -> void:
	if song == null or index < 0 or index >= song.phrases.size():
		return
	var before := song.marks_state()
	var after := before.duplicate(true)
	after.phrases.remove_at(index)
	_record_marks("Delete phrase", song, before, after)


func rename_phrase(index: int, phrase_name: String) -> void:
	if song == null or index < 0 or index >= song.phrases.size():
		return
	var before := song.marks_state()
	var after := before.duplicate(true)
	after.phrases[index].name = phrase_name
	_record_marks("Rename phrase", song, before, after)


## Record a change that was already made live on the song (dragging a phrase
## or the first-beat flag) as one undo step. `before` is song.marks_state() from
## when the drag began.
func commit_marks(action: String, before: Dictionary) -> void:
	if song and before != song.marks_state():
		_record_marks(action, song, before, song.marks_state())


## `from_state` -> `to_state` as one undo step; the song already shows
## `from_state` unless a drag has been live-editing it.
func _record_marks(action: String, s: Song, from_state: Dictionary, to_state: Dictionary) -> void:
	record(action, _apply_marks.bind(s, to_state), _apply_marks.bind(s, from_state), true)


func _apply_marks(s: Song, state: Dictionary) -> void:
	s.apply_marks_state(state)
	library.update(s)
	marks_changed.emit()
	transport_changed.emit()


# ---------------------------------------------------------------- songs

## Put a song on the timeline: its audio, tempo, length and linked show.
func load_song(s: Song) -> void:
	if s == song:
		return
	var was_playing := playing and not following_dj()
	playing = false
	position_beats = 0.0
	music_player.stop()
	song = s
	if s == null:
		music_player.stream = null
		song_title = ""
		show_name = "Untitled show"
		length_beats = 256.0
	else:
		music_player.stream = AudioDecoder.load_stream(s.file_path)
		if s.bpm > 0.0:
			bpm = s.bpm
		song_title = s.display_title()
		show_name = s.show_name
		length_beats = seconds_to_beats(s.duration)
		library.ensure_peaks(s)
	_load_show(s)
	song_changed.emit(s)
	transport_changed.emit()
	if was_playing and s:
		toggle_play()


## Drop files on the window or pick them in the import dialog. If nothing is
## on the timeline yet, the first new song is loaded.
func import_songs(paths: PackedStringArray) -> Array[Song]:
	var added := library.import_files(paths)
	if song == null and not added.is_empty():
		load_song(added[0])
	return added


## The waveform finished and the first-beat guess may have moved the grid.
func _on_song_updated(s: Song) -> void:
	if s == song:
		marks_changed.emit()
		transport_changed.emit()


func _on_library_changed() -> void:
	if song and not library.songs.has(song):
		load_song(null)


func _on_music_finished() -> void:
	playing = false
	position_beats = length_beats
	transport_changed.emit()


func set_workspace(value: Workspace) -> void:
	workspace = value
	workspace_changed.emit(value)


# ---------------------------------------------------------------- cues

func record_cue() -> void:
	var cue := cue_stack.record_cue("", 1.0)
	cues_changed.emit()
	record("Record cue", _insert_cue.bind(cue, cue_stack.cues.size() - 1), _remove_cue.bind(cue))


func _insert_cue(cue: LightCue, index: int) -> void:
	if not cue_stack.cues.has(cue):
		cue_stack.cues.insert(mini(index, cue_stack.cues.size()), cue)
		cues_changed.emit()


func _remove_cue(cue: LightCue) -> void:
	var i := cue_stack.cues.find(cue)
	if i < 0:
		return
	cue_stack.cues.remove_at(i)
	if cue_stack.current >= i:
		cue_stack.current -= 1 # the cue after it keeps being "next"
	cues_changed.emit()


func go_cue(index: int = -1) -> void:
	if index < 0:
		cue_stack.go()
	else:
		cue_stack.go_to(index)
	cues_changed.emit()


# ---------------------------------------------------------------- fixture groups

## The fixtures picked on stage right now (one, or the box-selected group).
func selection_fixtures() -> Array[DMXFixture]:
	if not selected_group.is_empty():
		return selected_group.duplicate()
	var list: Array[DMXFixture] = []
	if selected:
		list.append(selected)
	return list


## Save the picked fixtures (or `list`) as a named group, one undo step.
## Returns null when nothing is picked or the name is already used.
func make_group(group_name: String = "", list: Array = []) -> FixtureGroup:
	var members: Array = list if not list.is_empty() else selection_fixtures()
	if members.is_empty():
		return null
	var name_to_use := group_name.strip_edges()
	if name_to_use.is_empty():
		name_to_use = groups.next_name()
	if groups.is_name_taken(name_to_use):
		return null
	var g := FixtureGroup.new()
	g.group_name = name_to_use
	g.fixtures = _paths_in_rig_order(members)
	groups.add(g)
	record("Make group", groups.add.bind(g), groups.remove.bind(g))
	return g


func delete_group(g: FixtureGroup) -> void:
	groups.remove(g)
	record("Delete group", groups.remove.bind(g), groups.add.bind(g))


func rename_group(g: FixtureGroup, new_name: String) -> void:
	var before := g.group_name
	groups.rename(g, new_name)
	if g.group_name != before:
		record("Rename group", groups.rename.bind(g, g.group_name), groups.rename.bind(g, before))


## Make the picked fixtures the group's members.
func update_group(g: FixtureGroup) -> void:
	var members := selection_fixtures()
	if members.is_empty():
		return
	var before := g.fixtures.duplicate()
	var after := _paths_in_rig_order(members)
	record("Update group", groups.set_members.bind(g, after), groups.set_members.bind(g, before), true)


## The fixtures of a group still in the rig, in rig order.
func group_fixtures(g: FixtureGroup) -> Array[DMXFixture]:
	var list: Array[DMXFixture] = []
	for path in g.fixtures:
		var fx := rig.get_node_or_null(NodePath(path)) as DMXFixture
		if fx:
			list.append(fx)
	return list


## One click: pick every fixture of the group on stage and in the panels.
## Returns how many were picked.
func recall_group(g: FixtureGroup) -> int:
	var list := group_fixtures(g)
	pick(list)
	return list.size()


func _paths_in_rig_order(list: Array) -> PackedStringArray:
	var sorted := list.duplicate()
	sorted.sort_custom(func(a: Node, b: Node) -> bool: return a.get_index() < b.get_index())
	var paths := PackedStringArray()
	for fx: DMXFixture in sorted:
		paths.append(fixture_path(fx))
	return paths


# ---------------------------------------------------------------- looks

var _look_tween: Tween
var _applied_look: Look ## the look most recently applied, for the shelf highlight


## Store what the fixtures are doing now as a new look on the shelf.
## Returns null (and saves nothing) if another look already has that name.
func save_look(look_name: String = "") -> Look:
	var name_to_use := look_name.strip_edges()
	if name_to_use.is_empty():
		name_to_use = looks.next_name()
	if looks.is_name_taken(name_to_use):
		return null
	var look := Look.capture(rig, name_to_use)
	_applied_look = look # it is what is on stage right now
	looks.add(look)
	record("Save look", looks.add.bind(look), looks.remove.bind(look))
	return look


func delete_look(look: Look) -> void:
	if editing_look == look:
		cancel_look_edit()
	if _applied_look == look:
		_applied_look = null
	looks.remove(look)
	record("Delete look", looks.remove.bind(look), looks.add.bind(look))


func rename_look(look: Look, new_name: String) -> void:
	var before := look.look_name
	looks.rename(look, new_name)
	if look.look_name != before:
		record("Rename look", looks.rename.bind(look, look.look_name), looks.rename.bind(look, before))


## Fade the fixtures to a look (its own fade time unless `fade` is given),
## one undo step. Fixtures the look doesn't know about are left alone.
func apply_look(look: Look, fade: float = -1.0) -> void:
	var secs := look.fade_time if fade < 0.0 else fade
	var before := look.current_values(rig)
	_applied_look = look
	record("Apply look", _set_looks_values.bind(look.values, secs, look), _set_looks_values.bind(before, 0.0, null), true)


func applied_look() -> Look:
	return _applied_look


# Editing a look. Outside of this, changing fixtures never touches a saved look:
# "Save look" always makes a new one. Editing is a mode you enter on purpose
# (Edit on the shelf); the stage shows a badge while it is on, and you leave it
# with Save changes (the look takes what is on stage) or Cancel.

## The look being edited, or null.
var editing_look: Look
var _pre_edit_values: Dictionary = {} ## the stage before Edit, for Cancel


func is_editing_look() -> bool:
	return editing_look != null


## Put the look on stage (no fade) and start editing it.
func begin_look_edit(look: Look) -> void:
	if editing_look == look:
		return
	if editing_look:
		cancel_look_edit()
	_pre_edit_values = Look.capture(rig, "").values
	editing_look = look
	apply_look(look, 0.0)
	look_editing_changed.emit(look)
	looks_changed.emit()


## Store what is on stage now (and the fade time) into the look being edited.
func finish_look_edit(fade_time: float = -1.0) -> void:
	var look := editing_look
	if look == null:
		return
	var before := {"values": look.values.duplicate(true), "fade": look.fade_time}
	var after := {"values": Look.capture(rig, "").values, "fade": look.fade_time if fade_time < 0.0 else fade_time}
	editing_look = null
	_pre_edit_values = {}
	record("Edit look", _set_look_data.bind(look, after), _set_look_data.bind(look, before), true)
	look_editing_changed.emit(null)


## Leave editing without changing the look; the stage goes back to how it
## was before Edit was pressed.
func cancel_look_edit() -> void:
	if editing_look == null:
		return
	var restore := _pre_edit_values
	editing_look = null
	_pre_edit_values = {}
	_set_looks_values(restore, 0.0, null)
	look_editing_changed.emit(null)


func _set_look_data(look: Look, data: Dictionary) -> void:
	look.values = (data["values"] as Dictionary).duplicate(true)
	look.fade_time = float(data["fade"])
	looks_changed.emit()


func _set_looks_values(values: Dictionary, secs: float, look: Look) -> void:
	if _look_tween:
		_look_tween.kill()
		_look_tween = null
	cue_stack.stop() # a cue fade would fight the look
	var fade := secs > 0.0
	if fade:
		_look_tween = create_tween().set_parallel(true).set_trans(Tween.TRANS_SINE)
	var added := 0
	for path in values:
		var fx := rig.get_node_or_null(NodePath(str(path))) as DMXFixture
		if fx == null:
			continue # that fixture was removed since the look was saved
		var props: Dictionary = values[path]
		for prop in props:
			if fade:
				fx.tween_to(_look_tween, str(prop), props[prop], secs)
				added += 1
			else:
				fx.set(prop, props[prop])
	if fade and added == 0: # an empty Tween throws an error when it starts
		_look_tween.kill()
		_look_tween = null
	_applied_look = look
	looks_changed.emit()


# ---------------------------------------------------------------- positions

## Presets of where moving heads are aimed. Shows refer to them by id (see
## ShowClip / ShowPlayer), so updating a position changes every song using it.

var _position_tween: Tween


## The fixtures a new position is saved from: the selection, else every
## fixture that can aim.
func position_sources() -> Array[DMXFixture]:
	var list: Array[DMXFixture] = []
	var pool: Array = selected_group if not selected_group.is_empty() else ([selected] if selected else fixtures())
	for fx: DMXFixture in pool:
		if PositionPreset.can_aim(fx):
			list.append(fx)
	return list


## Store where the moving heads are aimed now as a new position. Returns null
## if the name is taken or nothing can aim.
func save_position(position_name: String = "") -> PositionPreset:
	var n := position_name.strip_edges()
	if n.is_empty():
		n = positions.next_name()
	if positions.is_name_taken(n):
		return null
	var p := PositionPreset.capture(rig, position_sources(), n)
	if p.values.is_empty():
		return null
	record("Save position", positions.add.bind(p), positions.remove.bind(p), true)
	return p


func delete_position(p: PositionPreset) -> void:
	record("Delete position", positions.remove.bind(p), positions.add.bind(p), true)


func rename_position(p: PositionPreset, new_name: String) -> void:
	var before := p.position_name
	positions.rename(p, new_name)
	if p.position_name != before:
		record("Rename position", positions.rename.bind(p, p.position_name), positions.rename.bind(p, before))


## Replace the aim of the fixtures in `p` that can aim (the selection, else
## all of them) with where they are now. Every show using `p` follows.
func update_position(p: PositionPreset) -> void:
	var before := p.values.duplicate(true)
	var after := before.duplicate(true)
	after.merge(PositionPreset.capture_values(rig, position_sources()), true)
	if after == before:
		return
	record("Update position", _set_position_values.bind(p, after), _set_position_values.bind(p, before), true)


func _set_position_values(p: PositionPreset, data: Dictionary) -> void:
	p.values = data.duplicate(true)
	positions_changed.emit()


## Aim the fixtures at a position (fading over `fade` seconds, its own time by
## default), one undo step. Fixtures it doesn't know are left alone.
func apply_position(p: PositionPreset, fade: float = -1.0) -> void:
	var secs := p.fade_time if fade < 0.0 else fade
	var before := p.current_values(rig)
	record("Apply position", _aim_fixtures.bind(p.values.duplicate(true), secs), _aim_fixtures.bind(before, 0.0), true)


func _aim_fixtures(values: Dictionary, secs: float) -> void:
	if _position_tween:
		_position_tween.kill()
		_position_tween = null
	var added := 0
	if secs > 0.0:
		_position_tween = create_tween().set_parallel(true).set_trans(Tween.TRANS_SINE)
	for path in values:
		var fx := rig.get_node_or_null(NodePath(str(path))) as DMXFixture
		if fx == null:
			continue
		for prop: String in values[path]:
			if _position_tween:
				fx.tween_to(_position_tween, prop, values[path][prop], secs)
				added += 1
			else:
				fx.set(prop, values[path][prop])
	if _position_tween and added == 0:
		_position_tween.kill()
		_position_tween = null


## Put a saved position or look on the timeline: a clip at `at` beats that
## plays it by reference. `kind` is "position" or "look". Fixtures that can't
## take it are left out; returns null if none can.
func add_reference_clip(kind: String, ref_id: String, ref_name: String, at: float, targets: Array) -> ShowClip:
	var paths := PackedStringArray()
	for fx: DMXFixture in targets:
		if EffectTemplates.supports(kind, fx):
			paths.append(fixture_path(fx))
	if paths.is_empty():
		return null
	var preset := EffectPreset.make(ref_name, kind, {"ref": ref_id}, 8.0)
	var clip := ShowClip.from_preset(preset, maxf(0.0, at), paths)
	clip.preset_id = "" # the reference is the link
	var sh := show
	record("Add " + kind, _attach_clip.bind(sh, clip, sh.clips.size()), _detach_clip.bind(sh, clip), true)
	select_clip(clip)
	return clip


## Make the effect preset a clip is linked to match the clip's own settings, so
## every clip linked to it follows. Built-in presets can't change.
func update_preset_from_clip(clip: ShowClip, p: EffectPreset) -> bool:
	if p == null or p.built_in or p.template != clip.template:
		return false
	var before := clip.to_data()
	var old := p.params.duplicate(true)
	var fresh := clip.effective_params(effects).duplicate(true)
	clip.preset_id = p.id
	record("Update effect preset", _set_preset_params.bind(p, fresh), _set_preset_params.bind(p, old), true)
	record_clip_change(clip, before, "Link effect to preset")
	return true


func _set_preset_params(p: EffectPreset, data: Dictionary) -> void:
	p.params = data.duplicate(true)
	effects.save(p)
	effects.presets_changed.emit()
	show_changed.emit()


## Detach a clip from its preset, keeping the settings it plays now.
func unlink_clip(clip: ShowClip) -> void:
	if clip.preset_id.is_empty():
		return
	var before := clip.to_data()
	clip.params = clip.effective_params(effects).duplicate(true)
	clip.preset_id = ""
	record_clip_change(clip, before, "Unlink effect from preset")


# ---------------------------------------------------------------- fallback looks

var _fallback_show: SongShow
var _fallback_tier: int = -1
var _fallback_dirty := true ## the rig changed since the cached look was built


## The built-in look to play right now, or null when the song's own show should
## play. It plays while a song with no clips is playing and the lights are live
## (following the DJ, or the Live workspace), and for tracks the DJ plays that
## aren't in the library. Evaluate it at fposmod(position_beats, FallbackLooks.CYCLE_BEATS).
func fallback_show() -> SongShow:
	var want := AppSettings.fallback_looks and playing and show.clips.is_empty() \
			and (following_dj() or workspace == Workspace.LIVE)
	if not want:
		_set_fallback(-1)
		return null
	var tier := FallbackLooks.tier_for(heard_bpm(), _fallback_tier)
	if _fallback_show == null or tier != _fallback_tier or _fallback_dirty:
		var paths := PackedStringArray()
		for fx in fixtures():
			paths.append(fixture_path(fx))
		_fallback_show = FallbackLooks.build(tier, paths)
		_fallback_dirty = false
	_set_fallback(tier)
	return _fallback_show


## The tempo the audience hears: the DJ's, pitch included, else the timeline's.
func heard_bpm() -> float:
	if following_dj() and dj.source.bpm > 0.0:
		return dj.source.bpm
	return bpm


## Name of the fallback look playing now ("Drive"), or "" when none is.
func fallback_name() -> String:
	return "" if _fallback_tier < 0 else FallbackLooks.tier_name(_fallback_tier as FallbackLooks.Tier)


func _set_fallback(tier: int) -> void:
	if tier == _fallback_tier:
		return
	_fallback_tier = tier
	if tier < 0:
		_fallback_show = null
	fallback_changed.emit("" if tier < 0 else FallbackLooks.tier_name(tier as FallbackLooks.Tier))


# ---------------------------------------------------------------- show (timeline clips)

## The loaded song's show. With no song loaded it is a scratch show that is not
## saved, so you can still try effects out.
var show: SongShow = SongShow.new()
var selected_clip: ShowClip


func _load_show(s: Song) -> void:
	select_clip(null)
	show_player.release_all()
	show = SongShow.new()
	if s and not s.show_id.is_empty():
		var path := library.show_path_for(s)
		if FileAccess.file_exists(path):
			var loaded := ResourceLoader.load(path, "", ResourceLoader.CACHE_MODE_IGNORE) as SongShow
			if loaded:
				show = loaded
		show.file_path = path
	show_changed.emit()


## Write a show to its file. The song's first clip gives it a show file.
func save_show(target: SongShow = null) -> void:
	var sh := target if target else show
	if sh.file_path.is_empty():
		if sh != show or song == null:
			return # scratch show
		if song.show_id.is_empty():
			song.show_id = song.id
			if song.show_name.is_empty():
				song.show_name = song.display_title()
			library.update(song)
		sh.file_path = library.show_path_for(song)
	DirAccess.make_dir_recursive_absolute(sh.file_path.get_base_dir())
	var err := ResourceSaver.save(sh, sh.file_path)
	if err != OK:
		push_warning("Could not save the show (error %d)" % err)


func select_clip(clip: ShowClip) -> void:
	if clip == selected_clip:
		return
	selected_clip = clip
	clip_selected.emit(clip)


## Drop a preset on the timeline: a new clip at `at` beats on these fixtures.
## Fixtures that can't do the effect (a sweep on a par) are left out; returns
## null if none of them can.
func add_clip(preset: EffectPreset, at: float, targets: Array[DMXFixture]) -> ShowClip:
	var paths := PackedStringArray()
	for fx in targets:
		if EffectTemplates.supports(preset.template, fx):
			paths.append(str(rig.get_path_to(fx)))
	if paths.is_empty():
		return null
	var clip := ShowClip.from_preset(preset, maxf(0.0, at), paths)
	var sh := show
	record("Add effect", _attach_clip.bind(sh, clip, sh.clips.size()), _detach_clip.bind(sh, clip), true)
	select_clip(clip)
	return clip


func remove_clip(clip: ShowClip) -> void:
	var sh := show
	var i := sh.clips.find(clip)
	if i < 0:
		return
	record("Delete effect", _detach_clip.bind(sh, clip), _attach_clip.bind(sh, clip, i), true)


## Copy of a clip right after it (same fixtures), selected.
func duplicate_clip(clip: ShowClip) -> ShowClip:
	var copy := ShowClip.new()
	copy.set_data(clip.to_data())
	copy.start = clip.end()
	var sh := show
	record("Duplicate effect", _attach_clip.bind(sh, copy, sh.clips.find(clip) + 1), _detach_clip.bind(sh, copy), true)
	select_clip(copy)
	return copy


## The clip was already changed (dragged, stretched, a setting moved): store the
## change from `before` (ShowClip.to_data()) as one undo step. Quick repeated
## edits of the same clip merge.
func record_clip_change(clip: ShowClip, before: Dictionary, action := "Edit effect", merge := false) -> void:
	var after := clip.to_data()
	if after == before:
		return
	var sh := show
	save_show(sh)
	show_changed.emit()
	record(action, _set_clip_data.bind(sh, clip, after), _set_clip_data.bind(sh, clip, before),
		false, ("clip%d" % clip.get_instance_id()) if merge else "")


## Save a clip's effect and settings as your own preset on the Effects shelf.
func save_clip_as_preset(clip: ShowClip, preset_name: String = "") -> EffectPreset:
	var n := preset_name.strip_edges()
	if n.is_empty():
		n = effects.unique_name(clip.clip_name if not clip.clip_name.is_empty() else EffectTemplates.display_name(clip.template))
	elif effects.is_name_taken(n):
		return null
	var p := EffectPreset.make(n, clip.template, clip.params.duplicate(true), clip.length)
	record("Save effect preset", effects.add.bind(p), effects.remove.bind(p), true)
	return p


func delete_preset(p: EffectPreset) -> void:
	if p.built_in:
		return
	record("Delete effect preset", effects.remove.bind(p), effects.add.bind(p), true)


## Fixtures in the rig that can run this effect.
func fixtures_supporting(template: String) -> Array[DMXFixture]:
	var list: Array[DMXFixture] = []
	for fx in fixtures():
		if EffectTemplates.supports(template, fx):
			list.append(fx)
	return list


## The fixtures a clip runs on (skipping any removed from the rig).
func clip_fixtures(clip: ShowClip) -> Array[DMXFixture]:
	var list: Array[DMXFixture] = []
	for path in clip.targets:
		var fx := rig.get_node_or_null(NodePath(path)) as DMXFixture
		if fx:
			list.append(fx)
	return list


func fixture_path(fx: DMXFixture) -> String:
	return str(rig.get_path_to(fx))


func _attach_clip(sh: SongShow, clip: ShowClip, index: int) -> void:
	if not sh.clips.has(clip):
		sh.clips.insert(clampi(index, 0, sh.clips.size()), clip)
	save_show(sh)
	if sh == show:
		show_changed.emit()


func _detach_clip(sh: SongShow, clip: ShowClip) -> void:
	sh.clips.erase(clip)
	save_show(sh)
	if clip == selected_clip:
		select_clip(null)
	if sh == show:
		show_changed.emit()


func _set_clip_data(sh: SongShow, clip: ShowClip, data: Dictionary) -> void:
	clip.set_data(data)
	save_show(sh)
	if sh == show:
		show_changed.emit()
		if clip == selected_clip:
			clip_selected.emit(clip) # the settings panel re-reads it


# ---------------------------------------------------------------- show file

## Called by ShowManager just before it replaces the show: let go of everything
## that points into the old one (selection, undo steps, running fades and effects).
func begin_show_load() -> void:
	history.clear_history()
	pick([]) # clears the stage view's selection too
	select(null)
	select_piece(null)
	select_clip(null)
	if editing_look:
		editing_look = null
		_pre_edit_values = {}
		look_editing_changed.emit(null)
	if _look_tween:
		_look_tween.kill()
		_look_tween = null
	_applied_look = null
	cue_stack.stop()
	show_player.release_all()
	look_clipboard.clear()


## Called when the new show is in place: tell the panels to read it again.
func end_show_load() -> void:
	rebuild_name_counters()
	fixtures_changed.emit()
	cues_changed.emit()
	looks_changed.emit()
	show_changed.emit()


## "Par 3" and "Par 7" in the rig: the next Par is "Par 8".
func rebuild_name_counters() -> void:
	_counters.clear()
	var rx := RegEx.create_from_string("^(.*\\S)\\s+(\\d+)$")
	for fx in fixtures():
		var m := rx.search(String(fx.name))
		if m:
			_counters[m.get_string(1)] = maxi(int(_counters.get(m.get_string(1), 0)), int(m.get_string(2)))


func _cues_to_data() -> Variant:
	var list: Array = []
	for cue in cue_stack.cues:
		list.append({"name": cue.cue_name, "fade": cue.fade_time, "values": cue.values})
	return {"cues": list}


func _cues_from_data(data: Variant) -> void:
	_cues_clear()
	if not data is Dictionary:
		return
	for e: Variant in (data as Dictionary).get("cues", []):
		var entry: Dictionary = e
		var cue := LightCue.new()
		cue.cue_name = str(entry.get("name", ""))
		cue.fade_time = float(entry.get("fade", 1.0))
		var values: Dictionary = ShowCodec.decode(entry.get("values", {}))
		for path: Variant in values:
			var props: Dictionary = values[path]
			if props.has("strobe"):
				props["strobe"] = int(props["strobe"]) # JSON has no ints
		cue.values = values
		cue_stack.cues.append(cue)


func _cues_clear() -> void:
	cue_stack.stop()
	cue_stack.cues.clear()
	cue_stack.current = -1


func _looks_to_data() -> Variant:
	var list: Array = []
	for l in looks.looks:
		list.append({"id": l.id, "name": l.look_name, "fade": l.fade_time, "values": l.values})
	return {"looks": list}


func _looks_from_data(data: Variant) -> void:
	var list: Array[Look] = []
	if data is Dictionary:
		for e: Variant in (data as Dictionary).get("looks", []):
			var entry: Dictionary = e
			var look := Look.new()
			look.id = str(entry.get("id", ""))
			look.look_name = str(entry.get("name", ""))
			look.fade_time = float(entry.get("fade", 2.0))
			var values: Dictionary = ShowCodec.decode(entry.get("values", {}))
			for path: Variant in values:
				var props: Dictionary = values[path]
				if props.has("strobe"):
					props["strobe"] = int(props["strobe"])
			look.values = values
			if look.id.is_empty():
				look.id = "%d_%04d" % [Time.get_unix_time_from_system(), randi() % 10000]
			list.append(look)
	looks.set_looks(list)


func _stage_to_data() -> Variant:
	return {"mirror_axis": "z" if symmetry.axis == StageSymmetry.Axis.Z else "x", "mirror_center": symmetry.center}


func _stage_from_data(data: Variant) -> void:
	if not data is Dictionary:
		return
	var d: Dictionary = data
	symmetry.axis = StageSymmetry.Axis.Z if str(d.get("mirror_axis", "x")) == "z" else StageSymmetry.Axis.X
	symmetry.center = ShowCodec.decode(d.get("mirror_center", Vector3.ZERO))


func _stage_reset() -> void:
	symmetry.axis = StageSymmetry.Axis.X
	symmetry.center = Vector3.ZERO


# ---------------------------------------------------------------- demo

## Four RGB pars and two movers in a loose arc, so a new user has something
## to click on. Bryan's real rig can replace this once profiles are saved.
func load_demo_rig() -> void:
	var catalog := FixtureCatalog.entries()
	var par: FixtureCatalog.Entry = catalog[1]
	var mover: FixtureCatalog.Entry = catalog[4]
	var colors: Array[Color] = [Color("ff3b6b"), Color("ffb547"), Color("38c6ff"), Color("8b5cff")]
	symmetry.suspended = true # the demo rig is already laid out; don't double it
	begin_step("Load demo rig") # one Ctrl+Z takes the whole rig away again
	# Clamped onto the front tubes of the two trusses, as the stage view would hang them.
	for i in 4:
		var fx := hang_fixture(par, FRONT_TRUSS_TUBE + Vector3(-3.0 + i * 2.0, 0, 0))
		fx.color = colors[i]
	for i in 2:
		var fx := hang_fixture(mover, BACK_TRUSS_TUBE + Vector3(-1.6 + i * 3.2, 0, 0))
		fx.color = Color("f5f0ff")
		fx.dimmer = 0.8
		fx.pan = 0.5 + (0.06 if i == 0 else -0.06)
		fx.tilt = 0.62
	# Two LED bars on the floor at the back wall, washing up it.
	var bar: FixtureCatalog.Entry = catalog[6]
	for i in 2:
		var fx := add_fixture(bar, Vector3(-2.6 + i * 5.2, StageFixture3D.mount_offset(bar.body), -5.55), StageRoom.mount_basis(Vector3.UP) * Basis(Vector3.UP, PI)) # lean towards the wall
		fx.color = Color("19d3c5")
	end_step()
	symmetry.suspended = false
	select(null)
