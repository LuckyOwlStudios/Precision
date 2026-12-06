extends SceneTree
## Switching a placed fixture's channel mode: same model, kept position / name /
## address, new footprint, overlap flagged, undo, library lists one row per model.
##   godot --headless --path . --script res://tests/channel_mode_test.gd

var _fails := 0


func _check(ok: bool, what: String) -> void:
	if not ok:
		_fails += 1
		push_error("FAIL: " + what)
	print(("ok   " if ok else "FAIL ") + what)


func _init() -> void:
	var main: Control = (load("res://ui/main/main_window.tscn") as PackedScene).instantiate()
	root.add_child(main)
	await process_frame
	var ctx: StudioContext = main.get_node("%Studio")
	var par: FixtureCatalog.Entry = FixtureCatalog.entries()[0]
	var modes := FixtureCatalog.modes_of(par.profile)
	_check(modes.size() == 2, "Generic RGB Par has two modes")
	var a := ctx.add_fixture(par, Vector3(1, 3, 0))
	var b := ctx.add_fixture(par, Vector3(3, 3, 0))
	await process_frame
	_check(a.profile.mode_name == "3ch" and b.start_address == 4, "second par is patched after the first")
	var pos := StudioContext.fixture_transform(a).origin
	var addr := a.start_address
	ctx.set_mode(a, modes[1].profile)
	_check(a.profile.channels.size() == 4, "now 4 channels")
	_check(a.start_address == addr and a.name == &"Par 1", "address and name kept")
	_check(StudioContext.fixture_transform(a).origin.is_equal_approx(pos), "position kept")
	_check(a.get_meta(StudioContext.META_PROFILE_LABEL) == "Generic RGB Par (4ch)", "label follows the mode")
	_check(DMXPatchInfo.build(ctx.fixtures()).has_problem(b), "growing into the neighbour is flagged")
	ctx.history.undo()
	_check(a.profile.channels.size() == 3, "undo restores the mode")
	_check(not DMXPatchInfo.build(ctx.fixtures()).has_problem(b), "overlap gone after undo")

	var rows := 0
	var lib: FixtureLibraryPanel = main.find_children("*", "FixtureLibraryPanel", true, false)[0]
	for g in lib._tree.get_root().get_children():
		for item in g.get_children():
			if String(item.get_text(0)).begins_with("Wash Bar Light") or String(item.get_text(0)).begins_with("Generic RGB Par"):
				rows += 1
	_check(rows == 2, "library lists one row per model (got %d)" % rows)

	var inspector: InspectorPanel = main.find_children("*", "InspectorPanel", true, false)[0]
	ctx.select(a)
	await process_frame
	var dd: OptionButton = inspector.get_node("%Mode")
	_check(dd.visible and dd.item_count == 2 and dd.selected == 0, "inspector shows the mode dropdown")
	dd.item_selected.emit(1)
	_check(a.profile.mode_name == "4ch", "dropdown switches the mode")
	quit(1 if _fails > 0 else 0)
