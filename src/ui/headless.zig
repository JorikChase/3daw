//! Root of the `test-ui` module: the headless part of src/ui (no GPU, no OS window), so the
//! tests build and run without the Dawn SDK. The full library root is `root.zig`.
pub const types = @import("types.zig");
pub const tokens = @import("tokens.zig");
pub const draw = @import("draw.zig");
pub const view = @import("view.zig");
pub const layout = @import("layout/kit.zig");
/// R14 §6 renderer primitives (shapes, plots, arcs, 7-segment, LED bars).
pub const prim = @import("prim.zig");
/// D59 / R14 §5 theme files (look + loader, hot reload, guard rails).
pub const look = @import("look.zig");
pub const theme = @import("theme.zig");
pub const panel_looks = @import("panel_looks.zig");
pub const skin = @import("skin.zig");
pub const die = @import("die.zig");
/// D65/D78 Alien Studio: animation clock + springs, backdrop/glass/orb editors.
pub const anim = @import("anim.zig");
pub const aero = @import("aero_ui.zig");

test {
    _ = tokens;
    _ = view;
    _ = layout;
    _ = prim;
    _ = look;
    _ = theme;
    _ = skin;
    _ = die;
    _ = @import("view_test.zig");
    _ = @import("glass.zig"); // R22 Liquid Glass components + LUT
    _ = @import("glass_switch.zig"); // D109: the glass switch in the Aero and 3die looks
    _ = @import("glass_slider.zig"); // D123: the bubble slider in the Aero and 3die looks
    _ = @import("float_glass.zig"); // D187: floating panels as Clear glass, text backings
    _ = @import("theme_test.zig");
    _ = @import("console_fx.zig");
    _ = @import("area_tree.zig");
    _ = @import("workspace.zig");
    _ = @import("areas_test.zig");
    _ = @import("ctx_menu_test.zig");
    _ = @import("help_test.zig");
    _ = @import("guide_test.zig"); // D166
    _ = @import("fl_pt_test.zig");
    _ = @import("patlib_test.zig"); // D94 pattern library list
    _ = @import("takes_auto_test.zig");
    _ = @import("rows_test.zig"); // D192
    _ = @import("fx_layer_ui.zig"); // D201 Effect Layers
    _ = @import("topbar_nav_ui.zig"); // D202 Compact power topbar navigation
    _ = @import("session_test.zig");
    _ = @import("click_fixes_test.zig"); // click-through fixes, D188–D190
    _ = @import("edit_menu_ui.zig"); // D177 J2 Edit menu
    _ = @import("live_workflow_test.zig");
    _ = @import("values_test.zig");
    _ = @import("panel_looks_test.zig");
    _ = @import("clip_view_test.zig"); // Clip View: boxes + sample editor
    _ = @import("clip_view_midi_test.zig"); // MIDI Clip View: boxes + the embedded piano roll
    _ = @import("live_layout_test.zig");
    _ = @import("live_layout2_test.zig");
    _ = @import("live_layout_leftovers_test.zig");
    _ = @import("tracks_groups_test.zig"); // D121 reorder + group tracks
    _ = @import("live_default_test.zig"); // D122 Live default, workspace menu, palette
    _ = @import("settings_test.zig"); // R25 settings menus + Audio panel
    _ = @import("layout_look_test.zig"); // D191 Layout & Look sheet
    _ = @import("devtools/panels.zig"); // Inspector, Command line, System log
    _ = @import("devtools_test.zig");
    _ = @import("history_test.zig"); // R27 H3 History panel
    _ = @import("helix_ui.zig"); // R39 PDB 8EE9 ATG structural slice & codon sonifier
    _ = @import("settings_menu.zig");
    _ = @import("responsive_test.zig");
    _ = anim;
    _ = aero;
    _ = @import("magic_ui.zig");
    _ = @import("station_ui.zig"); // D194
    _ = @import("station_test.zig");
    _ = @import("lab_ui.zig"); // D142 Specimen Lab
    _ = @import("lab_test.zig");
    _ = @import("specimen_proto.zig"); // D158 design study
    _ = @import("magic/tilemap.zig");
    _ = @import("magic/flow.zig"); // D110 sound pipeline
    _ = @import("magic/patch.zig"); // D110 cauldron patch contract
}
