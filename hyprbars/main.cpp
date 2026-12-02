#define WLR_USE_UNSTABLE

#include <unistd.h>

#include <any>
#include <hyprland/src/Compositor.hpp>
#include <hyprland/src/desktop/view/window/Window.hpp>
#include "compat.hpp"
#include <hyprland/src/desktop/view/window/WindowGroupMembership.hpp>

#include <hyprland/src/desktop/state/WindowState.hpp>
#include <hyprland/src/config/ConfigManager.hpp>
#include <hyprland/src/config/shared/parserUtils/ParserUtils.hpp>
#include <hyprland/src/render/Renderer.hpp>
#include <hyprland/src/event/EventBus.hpp>
#include <hyprland/src/desktop/rule/windowRule/WindowRuleEffectContainer.hpp>
#include <hyprland/src/config/lua/bindings/LuaBindingsInternal.hpp>
#include <hyprland/src/config/lua/types/LuaConfigColor.hpp>
#include <hyprland/src/state/MonitorState.hpp>

#include <hyprutils/string/VarList.hpp>

#include <algorithm>
#include <cctype>
#include <format>
#include <cstdio>
#include <cstdlib>

#include "barDeco.hpp"
#include "dragSession.hpp"
#include "globals.hpp"
#include "snap.hpp"
#include "frameFit.hpp"

#include <hyprland/src/config/lua/objects/LuaWindow.hpp>
#include <hyprland/src/desktop/state/FocusState.hpp>
#include <hyprland/src/managers/XWaylandManager.hpp>
// 0.57 posts IPC events through the socket-2 interface; the event
// manager that used to carry them is gone.
#include <hyprland/src/ipc/s2/S2.hpp>

extern "C" {
#include <lua.h>
#include <lauxlib.h>
}

// Do NOT change this function.
APICALL EXPORT std::string PLUGIN_API_VERSION() {
    return HYPRLAND_API_VERSION;
}

static void onNewWindow(PHLWINDOW window) {
    {
        // 0.57 keeps decorations as shared pointers on the window's presentation,
        // and the bar is now shared: the plugin API takes an SP.
        //
        // The old gate was `!window->m_X11DoesntWantBorders`. That field is gone in
        // 0.57 and the backend's traits carry no border flag any more (the decision
        // moved into the window's presentation), so the condition cannot be
        // translated: every window that has no bar of ours gets one, which is what
        // the pack wants on its own workspaces and what the tag gate then narrows.
        const auto DECOS = HB::decorations(window);
        if (std::ranges::any_of(DECOS, [](const auto& d) { return d && d->getDisplayName() == "Hyprbar"; }))
            return;

        auto bar = makeShared<CHyprBar>(window);
        g_pGlobalState->bars.emplace_back(bar);
        bar->m_self = bar;
        HyprlandAPI::addWindowDecoration(PHANDLE, window, std::move(bar));
    }
}

static void onPreConfigReload() {
    g_pGlobalState->buttons.clear();
}

static void onConfigReloaded() {
    for (auto& b : g_pGlobalState->bars) {
        if (!b)
            continue;

        b->onConfigReloaded();
    }
}

// (tim) Hyprland recreates its Lua event handler on every config reload, which
// drops the listener it had installed for our custom events. Without that
// listener the events no longer reach Lua's hl.on("hyprbars.drag") after the
// reload the plugin itself triggers at load -- the subscription silently
// registers but never fires. Re-register the events on each reload so the new
// handler subscribes again: removePluginEvent/addPluginEvent make the bus emit
// pluginEventRemoved / pluginEventAdded, which is what (re)binds the listener.
static void reRegisterEvents() {
    if (!g_pGlobalState || !g_pGlobalState->dragEvent || !g_pGlobalState->xModeEvent)
        return;

    HyprlandAPI::removeEvent(PHANDLE, "hyprbars.drag");
    HyprlandAPI::removeEvent(PHANDLE, "hyprbars.x_mode");
    HyprlandAPI::addEvent(PHANDLE, g_pGlobalState->dragEvent);
    HyprlandAPI::addEvent(PHANDLE, g_pGlobalState->xModeEvent);
}

static void onUpdateWindowRules(PHLWINDOW window) {
    const auto BARIT = std::find_if(g_pGlobalState->bars.begin(), g_pGlobalState->bars.end(), [window](const auto& bar) { return bar->getOwner() == window; });

    if (BARIT == g_pGlobalState->bars.end())
        return;

    (*BARIT)->updateRules();
    window->updateWindowData();
}

Hyprlang::CParseResult onNewButton(const char* K, const char* V) {
    std::string                 v = V;
    Hyprutils::String::CVarList vars(v);

    Hyprlang::CParseResult      result;

    // hyprbars-button = bgcolor, size, icon, action, fgcolor

    if (vars[0].empty() || vars[1].empty()) {
        result.setError("bgcolor and size cannot be empty");
        return result;
    }

    float size = 10;
    try {
        size = std::stof(vars[1]);
    } catch (std::exception& e) {
        result.setError("failed to parse size");
        return result;
    }

    bool userfg  = false;
    auto fgcolor = Config::ParserUtils::parseColor("rgb(ffffff)");
    auto bgcolor = Config::ParserUtils::parseColor(vars[0]);

    if (!bgcolor) {
        result.setError("invalid bgcolor");
        return result;
    }

    if (vars.size() == 5) {
        userfg  = true;
        fgcolor = Config::ParserUtils::parseColor(vars[4]);
    }

    if (!fgcolor) {
        result.setError("invalid fgcolor");
        return result;
    }

    g_pGlobalState->buttons.push_back(SHyprButton{vars[3], userfg, *fgcolor, *bgcolor, size, vars[2]});

    for (auto& b : g_pGlobalState->bars) {
        b->m_bButtonsDirty = true;
    }

    return result;
}

int newLuaButton(lua_State* L) {
    if (!lua_istable(L, 1))
        return Config::Lua::Bindings::Internal::configError(L, "add_button: expected a table { bg_color, fg_color, size, icon, action }");

    SHyprButton button;

    {
        Hyprutils::Utils::CScopeGuard x([L] { lua_pop(L, 1); });

        lua_getfield(L, 1, "bg_color");

        Config::Lua::CLuaConfigColor parser(0);
        auto                         err = parser.parse(L);
        if (err.errorCode != Config::Lua::PARSE_ERROR_OK)
            return Config::Lua::Bindings::Internal::configError(L, "add_button: failed to parse bg_color");

        button.bgcol = parser.parsed();
    }

    {
        Hyprutils::Utils::CScopeGuard x([L] { lua_pop(L, 1); });

        lua_getfield(L, 1, "fg_color");

        Config::Lua::CLuaConfigColor parser(0);
        auto                         err = parser.parse(L);
        if (err.errorCode != Config::Lua::PARSE_ERROR_OK)
            return Config::Lua::Bindings::Internal::configError(L, "add_button: failed to parse fg_color");

        button.userfg = true;
        button.fgcol = parser.parsed();
    }

    {
        Hyprutils::Utils::CScopeGuard x([L] { lua_pop(L, 1); });

        lua_getfield(L, 1, "size");

        if (!lua_isnumber(L, -1))
            return Config::Lua::Bindings::Internal::configError(L, "add_button: size must be an integer");

        button.size = lua_tointeger(L, -1);
    }

    {
        Hyprutils::Utils::CScopeGuard x([L] { lua_pop(L, 1); });

        lua_getfield(L, 1, "icon");

        if (!lua_isstring(L, -1))
            return Config::Lua::Bindings::Internal::configError(L, "add_button: icon must be a string");

        button.icon = lua_tostring(L, -1);
    }

    {
        Hyprutils::Utils::CScopeGuard x([L] { lua_pop(L, 1); });

        lua_getfield(L, 1, "action");

        if (!lua_isstring(L, -1))
            return Config::Lua::Bindings::Internal::configError(L, "add_button: action must be a string");

        button.cmd = lua_tostring(L, -1);
    }

    g_pGlobalState->buttons.push_back(std::move(button));

    for (auto& b : g_pGlobalState->bars) {
        b->m_bButtonsDirty = true;
    }

    return 0;
}

// Omarchy's floating workspaces configure this same plugin (it is already
// loaded) and add her own buttons. Those must not replace the pack's button or
// its metrics: they are stored beside them and drawn only on her windows.
static int luaClearButtons(lua_State* L) {
    (void)L;
    if (!g_pGlobalState)
        return 0;

    g_pGlobalState->buttons.clear();
    for (auto& b : g_pGlobalState->bars) {
        if (b)
            b->m_bButtonsDirty = true;
    }
    return 0;
}

static int luaStashOmarchy(lua_State* L) {
    (void)L;
    if (!g_pGlobalState || !g_pGlobalState->config.barHeight)
        return 0;

    auto& style          = g_pGlobalState->omarchy;
    style.set            = true;
    style.height         = g_pGlobalState->config.barHeight->value();
    style.textSize       = g_pGlobalState->config.barTextSize->value();
    style.padding        = g_pGlobalState->config.barPadding->value();
    style.buttonPadding  = g_pGlobalState->config.barButtonPadding->value();
    style.textFont       = g_pGlobalState->config.barTextFont->value();
    style.textAlign      = g_pGlobalState->config.barTextAlign->value();
    style.buttonsAlign   = g_pGlobalState->config.barButtonsAlignment->value();
    style.onDoubleClick  = g_pGlobalState->config.onDoubleClick->value();
    style.barColor       = CHyprColor{static_cast<uint64_t>(g_pGlobalState->config.barColor->value())};
    style.textColor      = CHyprColor{static_cast<uint64_t>(g_pGlobalState->config.textColor->value())};
    g_pGlobalState->omarchyButtons = g_pGlobalState->buttons;
    return 0;
}

static int luaOmarchyStyle(lua_State* L) {
    if (!g_pGlobalState || !lua_istable(L, 1))
        return 0;

    auto& style = g_pGlobalState->omarchy;
    style.set   = true;
    g_pGlobalState->omarchyButtons.clear();

    auto integer = [L](const char* key, int& dst) {
        lua_getfield(L, 1, key);
        if (lua_isnumber(L, -1))
            dst = lua_tointeger(L, -1);
        lua_pop(L, 1);
    };
    auto str = [L](const char* key, std::string& dst) {
        lua_getfield(L, 1, key);
        if (lua_isstring(L, -1))
            dst = lua_tostring(L, -1);
        lua_pop(L, 1);
    };
    auto color = [L](const char* key, CHyprColor& dst) {
        lua_getfield(L, 1, key);
        if (lua_isstring(L, -1)) {
            if (const auto parsed = Config::ParserUtils::parseColor(lua_tostring(L, -1)))
                dst = *parsed;
        }
        lua_pop(L, 1);
    };

    integer("bar_height", style.height);
    integer("bar_text_size", style.textSize);
    integer("bar_padding", style.padding);
    integer("bar_button_padding", style.buttonPadding);
    str("bar_text_font", style.textFont);
    str("bar_text_align", style.textAlign);
    str("bar_buttons_alignment", style.buttonsAlign);
    str("on_double_click", style.onDoubleClick);
    color("bar_color", style.barColor);

    lua_getfield(L, 1, "col");
    if (lua_istable(L, -1)) {
        lua_getfield(L, -1, "text");
        if (lua_isstring(L, -1)) {
            if (const auto parsed = Config::ParserUtils::parseColor(lua_tostring(L, -1)))
                style.textColor = *parsed;
        }
        lua_pop(L, 1);
    }
    lua_pop(L, 1);

    for (auto& b : g_pGlobalState->bars) {
        if (b)
            b->m_bButtonsDirty = true;
    }
    return 0;
}

static int luaOmarchyButton(lua_State* L) {
    if (!g_pGlobalState)
        return 0;

    const auto before = g_pGlobalState->buttons.size();
    const auto rc     = newLuaButton(L);
    if (rc != 0)
        return rc;

    if (g_pGlobalState->buttons.size() == before + 1) {
        g_pGlobalState->omarchyButtons.push_back(std::move(g_pGlobalState->buttons.back()));
        g_pGlobalState->buttons.pop_back();
    }
    return 0;
}

static int luaSnap(lua_State* L) {
    if (!lua_istable(L, 1))
        return Config::Lua::Bindings::Internal::configError(L, "snap: expected a table { kind, window? }");

    lua_getfield(L, 1, "kind");
    if (!lua_isstring(L, -1)) {
        lua_pop(L, 1);
        return Config::Lua::Bindings::Internal::configError(L, "snap: kind must be a string");
    }
    const auto kind = Snap::kindFromString(lua_tostring(L, -1));
    lua_pop(L, 1);
    if (kind == Snap::eKind::None)
        return Config::Lua::Bindings::Internal::configError(L, "snap: unknown kind");

    lua_getfield(L, 1, "window");
    PHLWINDOW window = nullptr;
    if (!lua_isnil(L, -1))
        window = Config::Lua::Bindings::Internal::windowFromLuaSelectorOrObject(L, -1, "hyprbars.snap");
    lua_pop(L, 1);
    if (!window)
        window = Desktop::focusState()->window();
    if (!window)
        return 0;

    Snap::applyKind(window, kind);
    return 0;
}

// The snap zone a window currently fills, or nil. An optional
// { gap, border, inset, top } tests the position against the zones that frame
// would produce, so a window snapped with no gaps, before the dock card resized,
// or while the bar was away for a shell restart is still recognised after the
// frame changes.
static int luaZone(lua_State* L) {
    PHLWINDOW w = nullptr;
    if (lua_gettop(L) >= 1 && !lua_isnil(L, 1))
        w = Config::Lua::Bindings::Internal::windowFromLuaSelectorOrObject(L, 1, "hyprbars.zone");
    if (!w)
        w = Desktop::focusState()->window();

    int gap = -1, border = -1, inset = -1, top = -1;
    if (lua_istable(L, 2)) {
        lua_getfield(L, 2, "gap");
        if (lua_isnumber(L, -1))
            gap = sc<int>(lua_tonumber(L, -1));
        lua_pop(L, 1);
        lua_getfield(L, 2, "border");
        if (lua_isnumber(L, -1))
            border = sc<int>(lua_tonumber(L, -1));
        lua_pop(L, 1);
        lua_getfield(L, 2, "inset");
        if (lua_isnumber(L, -1))
            inset = sc<int>(lua_tonumber(L, -1));
        lua_pop(L, 1);
        lua_getfield(L, 2, "top");
        if (lua_isnumber(L, -1))
            top = sc<int>(lua_tonumber(L, -1));
        lua_pop(L, 1);
    }

    Snap::assumeFrame(gap, border, inset, top);
    const auto kind = Snap::kindOf(w);
    Snap::assumeFrame(-1, -1, -1, -1);

    if (kind == Snap::eKind::None) {
        lua_pushnil(L);
        return 1;
    }
    lua_pushstring(L, Snap::kindToString(kind));
    return 1;
}

// The work frame the zones are fractions of: the monitor minus its reserved area
// and the dock inset (Snap::usable). The Lua layer's own clamp and its restore
// default take the same frame, so the two cannot drift apart.
static int luaUsable(lua_State* L) {
    const char* name = lua_isstring(L, 1) ? lua_tostring(L, 1) : nullptr;
    for (const auto& m : State::monitorState()->monitors()) {
        if (!m || (name && m->m_name != name))
            continue;
        const CBox box = Snap::usable(m);
        lua_newtable(L);
        lua_pushnumber(L, box.x);
        lua_setfield(L, -2, "x");
        lua_pushnumber(L, box.y);
        lua_setfield(L, -2, "y");
        lua_pushnumber(L, box.w);
        lua_setfield(L, -2, "w");
        lua_pushnumber(L, box.h);
        lua_setfield(L, -2, "h");
        return 1;
    }
    lua_pushnil(L);
    return 1;
}

// The bar top the work frame is built from, and the monitor's own reserved top
// right now. The two differ while the bar is gone for a moment (the shell
// restart an install ends with): the first is the number a snap uses -- it
// remembers the last bar -- and the second says whether the bar is there at all.
// A pass that places windows has to wait when the second is 0 and there is
// nothing remembered: the frame would be the whole screen and the windows would
// land at the top edge.
static int luaBarTop(lua_State* L) {
    const char* name = lua_isstring(L, 1) ? lua_tostring(L, 1) : nullptr;
    for (const auto& m : State::monitorState()->monitors()) {
        if (!m || (name && m->m_name != name))
            continue;
        lua_pushnumber(L, Snap::barTop(m));
        lua_pushnumber(L, m->m_reservedArea.top());
        return 2;
    }
    lua_pushnil(L);
    lua_pushnil(L);
    return 2;
}

// The height of a window's chrome (titlebar, plus the tabbar when it has one),
// 0 for a window with no bar: the strip a snap keeps free above the content and
// the number a group's shift is measured in (Snap::chromeH).
static int luaChromeHeight(lua_State* L) {
    PHLWINDOW w = nullptr;
    if (lua_gettop(L) >= 1 && !lua_isnil(L, 1))
        w = Config::Lua::Bindings::Internal::windowFromLuaSelectorOrObject(L, 1, "hyprbars.chrome_height");
    if (!w)
        w = Desktop::focusState()->window();
    lua_pushinteger(L, w ? Snap::chromeH(w) : 0);
    return 1;
}

// Where the content belongs after the chrome changed: the plugin's own chrome
// height, edge and usable area, so the config never has to guess them from the
// desktop's general:gaps_out (a No gaps workspace uses 0 and 1 there while its
// rules still report the desktop's 10 and 2, and measuring the fit with those cut
// 22px off a snapped box).
//
// Returns the new y and height, or nothing when the window has no monitor. The
// config still dispatches the move and the resize: this is the arithmetic and the
// policy, not the placement.
static int luaFitAfterChrome(lua_State* L) {
    PHLWINDOW w = nullptr;
    if (lua_gettop(L) >= 1 && !lua_isnil(L, 1))
        w = Config::Lua::Bindings::Internal::windowFromLuaSelectorOrObject(L, 1, "hyprbars.fit_after_chrome");
    if (!w) {
        lua_pushnil(L);
        return 1;
    }
    const double oldY = luaL_checknumber(L, 2);
    const double oldH = luaL_checknumber(L, 3);
    const double oldChrome = luaL_optnumber(L, 4, 0);
    PHLMONITOR mon = w->m_monitor.lock();
    if (!mon) {
        lua_pushnil(L);
        return 1;
    }
    const CBox area = Snap::usable(mon);
    const XMode::SFrameFit fit = XMode::fitAfterChromeGrow(
        {.x = 0, .y = oldY, .w = 0, .h = oldH}, oldChrome, Snap::chromeH(w),
        {.x = area.x, .y = area.y, .w = area.w, .h = area.h}, Snap::edge(w));
    lua_pushnumber(L, fit.y);
    lua_pushnumber(L, fit.h);
    return 2;
}

// The outer edge of a window's frame, gap plus border, as its workspace defines
// it (Snap::edge). Lua measures a group's shift and its fit with this, because
// the desktop's general:gaps_out is not what a No gaps workspace uses.
static int luaEdge(lua_State* L) {
    PHLWINDOW w = nullptr;
    if (lua_gettop(L) >= 1 && !lua_isnil(L, 1))
        w = Config::Lua::Bindings::Internal::windowFromLuaSelectorOrObject(L, 1, "hyprbars.edge");
    if (!w)
        w = Desktop::focusState()->window();
    lua_pushinteger(L, w ? Snap::edge(w) : 0);
    return 1;
}

// Step a window through the cycle sizes on one side (Snap::cycle), the press of
// Super+Alt+arrow: false when the window is on none of them, and the caller then
// snaps it to that side's zone.
static int luaCycle(lua_State* L) {
    PHLWINDOW w = nullptr;
    if (lua_gettop(L) >= 1 && !lua_isnil(L, 1))
        w = Config::Lua::Bindings::Internal::windowFromLuaSelectorOrObject(L, 1, "hyprbars.cycle");
    if (!w)
        w = Desktop::focusState()->window();
    const bool right = lua_isstring(L, 2) && std::string_view(lua_tostring(L, 2)) == "right";
    lua_pushboolean(L, w && Snap::cycle(w, right));
    return 1;
}

// Fit a window back inside its monitor's usable frame even when its box
// already fits by size. Lua runs this for every window when a monitor is
// unplugged or added (monitor.removed / monitor.added): Hyprland moves a
// floating window by the monitor offset only, so it can keep coordinates past
// an edge of the monitor that is left, where the ordinary clamp -- which
// leaves a box that fits alone -- never pulls it back. The forced pass pages
// the box, configures the client, and does not raise.
static int luaFit(lua_State* L) {
    PHLWINDOW w = nullptr;
    if (lua_gettop(L) >= 1 && !lua_isnil(L, 1))
        w = Config::Lua::Bindings::Internal::windowFromLuaSelectorOrObject(L, 1, "hyprbars.fit");
    if (!w)
        w = Desktop::focusState()->window();
    if (w)
        Snap::clampToWorkArea(w, true);
    return 0;
}

// Every mapped float, once per group. Lua uses this on monitor.added/removed
// so a Lua window object that fails to convert cannot skip a client.
static int luaFitAll(lua_State* L) {
    (void)L;
    for (const auto& w : Desktop::windowState()->windows())
        Snap::clampToWorkArea(w, true);
    return 0;
}

static int luaDragging(lua_State* L) {
    lua_pushboolean(L, g_pDragSession && g_pDragSession->inProgress());
    return 1;
}

static int luaDragWindow(lua_State* L) {
    const auto w = g_pDragSession ? g_pDragSession->window() : PHLWINDOW{};
    if (!w) {
        lua_pushnil(L);
        return 1;
    }
    Config::Lua::Objects::CLuaWindow::push(L, w);
    return 1;
}

static int luaDragOwns(lua_State* L) {
    PHLWINDOW w = nullptr;
    if (lua_gettop(L) >= 1 && !lua_isnil(L, 1))
        w = Config::Lua::Bindings::Internal::windowFromLuaSelectorOrObject(L, 1, "hyprbars.drag_owns");
    lua_pushboolean(L, g_pDragSession && g_pDragSession->owns(w));
    return 1;
}

// Lua's raise runs on every focus. Hyprland has already marked a floating
// window allowed-over by then; this clears it without alter_zorder's mouse
// simulation, which would focus yet another window.
// One dispatch for "bring this window to the front and focus it". alter_zorder
// ends in simulateMouseMovement, which re-emits the mouse move synchronously and
// re-enters the tab drag; two hyprctl dispatches also race each other. This does
// neither.
static int luaRaise(lua_State* L) {
    PHLWINDOW w = nullptr;
    if (lua_gettop(L) >= 1 && !lua_isnil(L, 1))
        w = Config::Lua::Bindings::Internal::windowFromLuaSelectorOrObject(L, 1, "hyprbars.raise");
    if (!w)
        w = Desktop::focusState()->window();
    raiseAndFocus(w);
    return 0;
}

static int luaHoldUnderFullscreen(lua_State* L) {
    PHLWINDOW w = nullptr;
    if (lua_gettop(L) >= 1 && !lua_isnil(L, 1))
        w = Config::Lua::Bindings::Internal::windowFromLuaSelectorOrObject(L, 1, "hyprbars.hold_under_fullscreen");
    lua_pushboolean(L, holdUnderFullscreen(w));
    return 1;
}

// Nested Hyprland toplevels share one class (aquamarine, the wayland backend's
// app id; some builds still say Hyprland). Same-app grouping would put every
// nest in one tab. The titlebar stays — this only refuses the group. The same
// list lives in hypr/x-mode/group.lua, which Lua checks before it asks here.
static bool neverGroupClass(const PHLWINDOW& w) {
    std::string cls = HB::initialAppID(w).empty() ? HB::appID(w) : HB::initialAppID(w);
    for (auto& c : cls)
        c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
    return cls == "aquamarine" || cls == "hyprland";
}

// Same classification Hyprland uses for auto-group / float: override-redirect,
// modal, X11 menu/combo/tooltip types, transients, and xdg children. Size is
// not a signal — a small document is still a document.
static int luaGroupable(lua_State* L) {
    PHLWINDOW w = nullptr;
    if (lua_gettop(L) >= 1 && !lua_isnil(L, 1))
        w = Config::Lua::Bindings::Internal::windowFromLuaSelectorOrObject(L, 1, "hyprbars.groupable");
    if (!w) {
        lua_pushboolean(L, false);
        return 1;
    }
    if (neverGroupClass(w) || HB::overrideRedirect(w) || HB::modal(w) || HB::suggestsFloat(w)) {
        lua_pushboolean(L, false);
        return 1;
    }
    lua_pushboolean(L, true);
    return 1;
}

// The runtime line is the plugin's: it says what the flag is right now, and the
// shell reads it to hide the dock. That is the whole of what this writes.
//
// `~/.local/state/omarchy-x-mode/enabled` is *not* written here, on purpose. It is
// the user's choice, owned by the bar toggle (Toggle.qml), and the pack's own off
// path reads it at load to decide which branch the config takes. Writing it from
// here made a runtime call -- the off path, a nest scenario, someone probing with
// `hyprctl eval` -- flip the persisted choice: the desktop came back off after the
// next reload with nobody having asked for it. Divergence between the two is
// legitimate for exactly as long as a runtime call lasts: the flag is the truth
// for the session, the file for the next one.
static void writeXModeState(bool on) {
    const auto  line    = on ? "on\n" : "off\n";
    const char* runtime = std::getenv("XDG_RUNTIME_DIR");
    const auto  rt      = std::format("{}/omarchy-x-mode.state", runtime && *runtime ? runtime : "/tmp");
    writeStateFile(rt, line);
}

// The user's choice, read once at plugin init so the flag starts where the last
// session left it. Only the bar toggle writes this file (see writeXModeState).
static bool readPersistedXMode() {
    const char* home = std::getenv("HOME");
    if (!home || !*home)
        return true;
    const auto path = std::format("{}/.local/state/omarchy-x-mode/enabled", home);
    FILE*      f    = std::fopen(path.c_str(), "r");
    if (!f)
        return true;
    char buf[8]{};
    std::fgets(buf, sizeof(buf), f);
    std::fclose(f);
    return !(buf[0] == 'o' && buf[1] == 'f');
}

static void applyXMode(bool on) {
    if (!g_pGlobalState)
        return;
    if (g_pGlobalState->xModeOn == on) {
        writeXModeState(on);
        return;
    }
    g_pGlobalState->xModeOn = on;
    if (!on && g_pDragSession)
        g_pDragSession->cancel();
    for (auto& b : g_pGlobalState->bars) {
        if (b)
            b->applyEnabled();
    }
    writeXModeState(on);
    if (g_pGlobalState->xModeEvent)
        (void)g_pGlobalState->xModeEvent->emit({on});
        IPC::Socket2::sock()->postEvent({.event = "xmode", .data = on ? "on" : "off"});
}

static int luaXMode(lua_State* L) {
    if (lua_gettop(L) >= 1 && !lua_isnil(L, 1)) {
        bool on = true;
        if (lua_isboolean(L, 1))
            on = lua_toboolean(L, 1);
        else if (lua_isstring(L, 1)) {
            const char* s = lua_tostring(L, 1);
            on = !(s && (s[0] == 'o' || s[0] == 'O') && (s[1] == 'f' || s[1] == 'F'));
            if (s && (s[0] == '0' || ((s[0] == 'f' || s[0] == 'F') && s[1] == 'a')))
                on = false;
            if (s && (s[0] == 't' || s[0] == 'T' || s[0] == '1'))
                on = true;
        }
        applyXMode(on);
    }
    lua_pushboolean(L, xModeEnabled());
    return 1;
}

APICALL EXPORT PLUGIN_DESCRIPTION_INFO PLUGIN_INIT(HANDLE handle) {
    PHANDLE = handle;

    const std::string HASH        = __hyprland_api_get_hash();
    const std::string CLIENT_HASH = __hyprland_api_get_client_hash();

    if (HASH != CLIENT_HASH) {
        HyprlandAPI::addNotification(PHANDLE, "[hyprbars] Failure in initialization: Version mismatch (headers ver is not equal to running hyprland ver)",
                                     CHyprColor{1.0, 0.2, 0.2, 1.0}, 5000);
        throw std::runtime_error("[hb] Version mismatch");
    }

    g_pGlobalState                    = makeUnique<SGlobalState>();
    g_pGlobalState->nobarRuleIdx        = Desktop::Rule::windowEffects()->registerEffect("hyprbars:no_bar");
    g_pGlobalState->alwaysTabbarRuleIdx = Desktop::Rule::windowEffects()->registerEffect("hyprbars:always_tabbar");
    g_pGlobalState->compactTabsRuleIdx  = Desktop::Rule::windowEffects()->registerEffect("hyprbars:compact_tabs");
    g_pGlobalState->barColorRuleIdx   = Desktop::Rule::windowEffects()->registerEffect("hyprbars:bar_color");
    g_pGlobalState->titleColorRuleIdx = Desktop::Rule::windowEffects()->registerEffect("hyprbars:title_color");

    static auto P  = Event::bus()->m_events.window.open.listen([&](PHLWINDOW w) { onNewWindow(w); });
    static auto P3 = Event::bus()->m_events.window.updateRules.listen([&](PHLWINDOW w) { onUpdateWindowRules(w); });
    // Single close path for the whole pack: Hyprland's unmap refocus picks a
    // group sibling but never raises the group, so the previously active app
    // stays on top. Cmd+W, the tabbar close button and an app closing its own
    // window all end up here. Keep the group focused on its previous tab.
    // Only for the focused window: a background app closing a background
    // window must not steal focus. The window.close event is emitted before
    // Hyprland resets focus, so the closing window is still the focused one.
    static auto PClose = Event::bus()->m_events.window.close.listen([&](PHLWINDOW w) {
        if (!xModeEnabled() || !w || w != Desktop::focusState()->window())
            return;
        keepGroupFocusOnClose(w);
    });
    // plugin:hyprbars:tab_close_active_only gates the tabbar ✕ on focus, but
    // renderPass is only reached when the deco is redrawn, so a focus change
    // must damage the bars itself or the ✕ would linger.
    static auto PFocus = Event::bus()->m_events.window.active.listen([&](PHLWINDOW w, Desktop::eFocusReason r) {
        if (!xModeEnabled() || !g_pGlobalState->config.tabCloseActiveOnly || !g_pGlobalState->config.tabCloseActiveOnly->value())
            return;
        // The bars are owned by unique_ptrs (see onNewWindow), so the weak
        // pointers must not be lock()ed -- that asserts. Use operator-> like the
        // other loops do.
        for (auto& bar : g_pGlobalState->bars) {
            if (bar)
                bar->damageEntire();
        }
    });

    g_pGlobalState->config.barColor            = makeShared<Config::Values::CColorValue>("plugin:hyprbars:bar_color", "Change the bar color", 0x88333333);
    g_pGlobalState->config.textColor           = makeShared<Config::Values::CColorValue>("plugin:hyprbars:col.text", "Change the text color", 0xffffffff);
    g_pGlobalState->config.inactiveButtonColor = makeShared<Config::Values::CColorValue>(
        "plugin:hyprbars:inactive_button_color", "Change the inactive button's color. 0x00000000 means unset", 0x00000000);
    g_pGlobalState->config.barHeight       = makeShared<Config::Values::CIntValue>("plugin:hyprbars:bar_height", "Change the bar's height", 15);
    g_pGlobalState->config.barTextSize     = makeShared<Config::Values::CIntValue>("plugin:hyprbars:bar_text_size", "Change the bar's text size", 10);
    g_pGlobalState->config.barTextWeight   = makeShared<Config::Values::CFontWeightValue>("plugin:hyprbars:bar_text_weight", "Bar's title text weight (e.g. \"bold\" or an integer 100-1000)", 400);
    g_pGlobalState->config.barTitleEnabled = makeShared<Config::Values::CBoolValue>("plugin:hyprbars:bar_title_enabled", "Whether to enable titles in the bar", true);
    g_pGlobalState->config.barBlur         = makeShared<Config::Values::CBoolValue>("plugin:hyprbars:bar_blur", "Whether to enable blur of the bar", false);
    g_pGlobalState->config.barTextFont     = makeShared<Config::Values::CStringValue>("plugin:hyprbars:bar_text_font", "Bar's text font", "Sans");
    g_pGlobalState->config.barTextAlign    = makeShared<Config::Values::CStringValue>("plugin:hyprbars:bar_text_align", "Bar's text alignment", "center");
    g_pGlobalState->config.barPartOfWindow =
        makeShared<Config::Values::CBoolValue>("plugin:hyprbars:bar_part_of_window", "Whether the bar is a part of the window (reserves space)", true);
    g_pGlobalState->config.barPrecedenceOverBorder =
        makeShared<Config::Values::CBoolValue>("plugin:hyprbars:bar_precedence_over_border", "Whether the bar is before, or after the border", false);
    g_pGlobalState->config.barButtonsAlignment = makeShared<Config::Values::CStringValue>("plugin:hyprbars:bar_buttons_alignment", "Alignment of the bar buttons", "right");
    g_pGlobalState->config.barPadding          = makeShared<Config::Values::CIntValue>("plugin:hyprbars:bar_padding", "Padding of the bar", 7);
    g_pGlobalState->config.barButtonPadding    = makeShared<Config::Values::CIntValue>("plugin:hyprbars:bar_button_padding", "Padding of the bar buttons", 5);
    g_pGlobalState->config.enabled             = makeShared<Config::Values::CBoolValue>("plugin:hyprbars:enabled", "Whether bars are enabled", true);
    g_pGlobalState->config.iconOnHover         = makeShared<Config::Values::CBoolValue>("plugin:hyprbars:icon_on_hover", "Whether to use an icon on hover of the buttons", false);
    g_pGlobalState->config.onDoubleClick       = makeShared<Config::Values::CStringValue>("plugin:hyprbars:on_double_click", "Action to execute on double click of the bar", "");

    // (tim) x-mode: the tabbar height and the tunables of the Lua snap/grouping
    // engine, as real Hyprland config keys so they are edited in the config.
    g_pGlobalState->config.tabHeight = makeShared<Config::Values::CIntValue>("plugin:hyprbars:tab_height", "Height of the group tabbar", 24);
    g_pGlobalState->config.tabCloseActiveOnly =
        makeShared<Config::Values::CBoolValue>("plugin:hyprbars:tab_close_active_only", "Only show and act on the close button of the current tab, and only while the group has focus", false);
    g_pGlobalState->config.compactTabs =
        makeShared<Config::Values::CBoolValue>("plugin:hyprbars:compact_tabs", "Put group tabs in the titlebar (Chrome-like), instead of a second row", false);
    g_pGlobalState->config.xModeDockInset =
        makeShared<Config::Values::CIntValue>("plugin:hyprbars:x_mode_dock_inset", "Right snap inset: dock card plus half of gaps_out (set by x-mode.lua)", 45);
    g_pGlobalState->config.xModeBarTopMemoryMs = makeShared<Config::Values::CIntValue>(
        "plugin:hyprbars:x_mode_bar_top_memory_ms",
        "How long the last seen bar top covers the bar being gone (a shell restart); 0 uses only the live reserved top", 10000);
    g_pGlobalState->config.xModeSnapMargin =
        makeShared<Config::Values::CIntValue>("plugin:hyprbars:x_mode_snap_margin", "Thickness (px) of the screen-edge strip that starts a snap", 12);
    g_pGlobalState->config.xModeSnapCorner =
        makeShared<Config::Values::CIntValue>("plugin:hyprbars:x_mode_snap_corner", "Corner square (px) that picks a quarter snap", 20);
    g_pGlobalState->config.xModeSnapShortEdge =
        makeShared<Config::Values::CIntValue>("plugin:hyprbars:x_mode_snap_short_edge", "Along a side edge, px from top/bottom that pick a top/bottom half", 145);
    g_pGlobalState->config.xModeSnapTopSlop =
        makeShared<Config::Values::CIntValue>("plugin:hyprbars:x_mode_snap_top_slop", "Extra px below the reserved top (top bar) that still maximize", 8);
    g_pGlobalState->config.xModeSnapTopHalf =
        makeShared<Config::Values::CBoolValue>("plugin:hyprbars:x_mode_snap_top_half", "Side-edge short strip at the top picks a top half", false);
    g_pGlobalState->config.xModeSnapBottomHalf =
        makeShared<Config::Values::CBoolValue>("plugin:hyprbars:x_mode_snap_bottom_half", "Side-edge short strip at the bottom picks a bottom half", false);
    g_pGlobalState->config.xModeAlmostMaximizePercent =
        makeShared<Config::Values::CIntValue>("plugin:hyprbars:x_mode_almost_maximize_percent", "Size of the almost-maximize window, in percent", 90);
    g_pGlobalState->config.xModeGroupMinWidth =
        makeShared<Config::Values::CIntValue>("plugin:hyprbars:x_mode_group_min_width", "Windows narrower than this (px) are not auto-grouped", 400);
    g_pGlobalState->config.xModeGroupMinHeight =
        makeShared<Config::Values::CIntValue>("plugin:hyprbars:x_mode_group_min_height", "Windows shorter than this (px) are not auto-grouped", 300);
    g_pGlobalState->config.xModeWorkspaceTag = makeShared<Config::Values::CStringValue>(
        "plugin:hyprbars:x_mode_workspace_tag",
        "Only windows carrying this tag get a titlebar (empty: every window)", "xmode-workspace");

    HyprlandAPI::addConfigValueV2(PHANDLE, g_pGlobalState->config.barColor);
    HyprlandAPI::addConfigValueV2(PHANDLE, g_pGlobalState->config.textColor);
    HyprlandAPI::addConfigValueV2(PHANDLE, g_pGlobalState->config.inactiveButtonColor);
    HyprlandAPI::addConfigValueV2(PHANDLE, g_pGlobalState->config.barHeight);
    HyprlandAPI::addConfigValueV2(PHANDLE, g_pGlobalState->config.barTextSize);
    HyprlandAPI::addConfigValueV2(PHANDLE, g_pGlobalState->config.barTextWeight);
    HyprlandAPI::addConfigValueV2(PHANDLE, g_pGlobalState->config.barTitleEnabled);
    HyprlandAPI::addConfigValueV2(PHANDLE, g_pGlobalState->config.barBlur);
    HyprlandAPI::addConfigValueV2(PHANDLE, g_pGlobalState->config.barTextFont);
    HyprlandAPI::addConfigValueV2(PHANDLE, g_pGlobalState->config.barTextAlign);
    HyprlandAPI::addConfigValueV2(PHANDLE, g_pGlobalState->config.barPartOfWindow);
    HyprlandAPI::addConfigValueV2(PHANDLE, g_pGlobalState->config.barPrecedenceOverBorder);
    HyprlandAPI::addConfigValueV2(PHANDLE, g_pGlobalState->config.barButtonsAlignment);
    HyprlandAPI::addConfigValueV2(PHANDLE, g_pGlobalState->config.barPadding);
    HyprlandAPI::addConfigValueV2(PHANDLE, g_pGlobalState->config.barButtonPadding);
    HyprlandAPI::addConfigValueV2(PHANDLE, g_pGlobalState->config.enabled);
    HyprlandAPI::addConfigValueV2(PHANDLE, g_pGlobalState->config.iconOnHover);
    HyprlandAPI::addConfigValueV2(PHANDLE, g_pGlobalState->config.onDoubleClick);
    HyprlandAPI::addConfigValueV2(PHANDLE, g_pGlobalState->config.tabHeight);
    HyprlandAPI::addConfigValueV2(PHANDLE, g_pGlobalState->config.tabCloseActiveOnly);
    HyprlandAPI::addConfigValueV2(PHANDLE, g_pGlobalState->config.compactTabs);
    HyprlandAPI::addConfigValueV2(PHANDLE, g_pGlobalState->config.xModeDockInset);
    HyprlandAPI::addConfigValueV2(PHANDLE, g_pGlobalState->config.xModeBarTopMemoryMs);
    g_pGlobalState->config.omarchyWorkspaceTag = makeShared<Config::Values::CStringValue>(
        "plugin:hyprbars:workspace_tag", "Omarchy's name for x_mode_workspace_tag (either one gates the titlebar)", "");
    g_pGlobalState->config.omarchyButtonRounding =
        makeShared<Config::Values::CStringValue>("plugin:hyprbars:button_rounding", "Accepted for Omarchy's titlebars build; not used here", "");
    HyprlandAPI::addConfigValueV2(PHANDLE, g_pGlobalState->config.xModeWorkspaceTag);
    HyprlandAPI::addConfigValueV2(PHANDLE, g_pGlobalState->config.omarchyWorkspaceTag);
    HyprlandAPI::addConfigValueV2(PHANDLE, g_pGlobalState->config.omarchyButtonRounding);
    HyprlandAPI::addConfigValueV2(PHANDLE, g_pGlobalState->config.xModeSnapMargin);
    HyprlandAPI::addConfigValueV2(PHANDLE, g_pGlobalState->config.xModeSnapCorner);
    HyprlandAPI::addConfigValueV2(PHANDLE, g_pGlobalState->config.xModeSnapShortEdge);
    HyprlandAPI::addConfigValueV2(PHANDLE, g_pGlobalState->config.xModeSnapTopSlop);
    HyprlandAPI::addConfigValueV2(PHANDLE, g_pGlobalState->config.xModeSnapTopHalf);
    HyprlandAPI::addConfigValueV2(PHANDLE, g_pGlobalState->config.xModeSnapBottomHalf);
    HyprlandAPI::addConfigValueV2(PHANDLE, g_pGlobalState->config.xModeAlmostMaximizePercent);
    HyprlandAPI::addConfigValueV2(PHANDLE, g_pGlobalState->config.xModeGroupMinWidth);
    HyprlandAPI::addConfigValueV2(PHANDLE, g_pGlobalState->config.xModeGroupMinHeight);

    // 0.57 has one config type. The legacy keyword path is gone with it.
    {
        HyprlandAPI::addLuaFunction(PHANDLE, "hyprbars", "add_button", ::newLuaButton);
        HyprlandAPI::addLuaFunction(PHANDLE, "hyprbars", "clear_buttons", ::luaClearButtons);
        HyprlandAPI::addLuaFunction(PHANDLE, "hyprbars", "stash_omarchy", ::luaStashOmarchy);
        HyprlandAPI::addLuaFunction(PHANDLE, "hyprbars", "omarchy_style", ::luaOmarchyStyle);
        HyprlandAPI::addLuaFunction(PHANDLE, "hyprbars", "omarchy_button", ::luaOmarchyButton);
        HyprlandAPI::addLuaFunction(PHANDLE, "hyprbars", "snap", ::luaSnap);
        HyprlandAPI::addLuaFunction(PHANDLE, "hyprbars", "zone", ::luaZone);
        HyprlandAPI::addLuaFunction(PHANDLE, "hyprbars", "usable", ::luaUsable);
        HyprlandAPI::addLuaFunction(PHANDLE, "hyprbars", "bar_top", ::luaBarTop);
        HyprlandAPI::addLuaFunction(PHANDLE, "hyprbars", "chrome_height", ::luaChromeHeight);
        HyprlandAPI::addLuaFunction(PHANDLE, "hyprbars", "fit_after_chrome", ::luaFitAfterChrome);
        HyprlandAPI::addLuaFunction(PHANDLE, "hyprbars", "edge", ::luaEdge);
        HyprlandAPI::addLuaFunction(PHANDLE, "hyprbars", "cycle", ::luaCycle);
        HyprlandAPI::addLuaFunction(PHANDLE, "hyprbars", "fit", ::luaFit);
        HyprlandAPI::addLuaFunction(PHANDLE, "hyprbars", "fit_all", ::luaFitAll);
        HyprlandAPI::addLuaFunction(PHANDLE, "hyprbars", "dragging", ::luaDragging);
        HyprlandAPI::addLuaFunction(PHANDLE, "hyprbars", "drag_window", ::luaDragWindow);
        HyprlandAPI::addLuaFunction(PHANDLE, "hyprbars", "drag_owns", ::luaDragOwns);
        HyprlandAPI::addLuaFunction(PHANDLE, "hyprbars", "groupable", ::luaGroupable);
        HyprlandAPI::addLuaFunction(PHANDLE, "hyprbars", "hold_under_fullscreen", ::luaHoldUnderFullscreen);
        HyprlandAPI::addLuaFunction(PHANDLE, "hyprbars", "raise", ::luaRaise);
        HyprlandAPI::addLuaFunction(PHANDLE, "hyprbars", "x_mode", ::luaXMode);
    }

    g_pGlobalState->dragEvent = makeShared<Event::CEventBus::CCustomEvent>(
        "hyprbars.drag", std::vector<Event::CEventBus::CCustomEvent::eType>{
                             Event::CEventBus::CCustomEvent::TYPE_BOOL,
                             Event::CEventBus::CCustomEvent::TYPE_WINDOW,
                         });
    HyprlandAPI::addEvent(PHANDLE, g_pGlobalState->dragEvent);
    g_pGlobalState->xModeEvent = makeShared<Event::CEventBus::CCustomEvent>(
        "hyprbars.x_mode", std::vector<Event::CEventBus::CCustomEvent::eType>{
                               Event::CEventBus::CCustomEvent::TYPE_BOOL,
                           });
    HyprlandAPI::addEvent(PHANDLE, g_pGlobalState->xModeEvent);
    g_pDragSession = makeUnique<CDragSession>();
    static auto P4 = Event::bus()->m_events.config.preReload.listen([&] { onPreConfigReload(); });
    static auto P5 = Event::bus()->m_events.config.reloaded.listen([&] {
        reRegisterEvents();
        onConfigReloaded();
    });

    // add deco to existing windows
    for (auto& w : Desktop::windowState()->windows()) {
        if (w->isHidden() || !HB::mapped(w))
            continue;

        onNewWindow(w);
    }

    HyprlandAPI::reloadConfig();

    if (!readPersistedXMode())
        applyXMode(false);

    // The name is "hyprbars", and that is not cosmetic: Omarchy's own layout toggle
    // asks `hyprctl plugin list` for a plugin named exactly that before it decides
    // whether a floating workspace needs a config restart
    // (omarchy-hyprland-workspace-layout-toggle, "needs a reload to bring it in").
    // Renaming this to x-mode-hyprbars made that check answer no, so every cycle
    // onto floating reloaded the whole config -- which replays the mode files and
    // put the workspace back to the default (xmode), so the next click of the cycle
    // started from the wrong layout. Which plugin is ours is a question about the
    // path it was loaded from, not about this string.
    return {"hyprbars", "A plugin to add title bars to windows.", "Vaxry", "1.0"};
}

APICALL EXPORT void PLUGIN_EXIT() {
    g_pDragSession.reset();
    if (g_pGlobalState && g_pGlobalState->dragEvent)
        HyprlandAPI::removeEvent(PHANDLE, "hyprbars.drag");
    if (g_pGlobalState && g_pGlobalState->xModeEvent)
        HyprlandAPI::removeEvent(PHANDLE, "hyprbars.x_mode");

    // (tim) Unloading a plugin does not destroy its window decorations, so
    // remove our bars from every window first; otherwise the titlebars stay on
    // screen after the plugin is unloaded.
    {
        auto bars = g_pGlobalState->bars;
        for (auto& b : bars) {
            if (b)
                HyprlandAPI::removeWindowDecoration(PHANDLE, b.get());
        }
    }

    for (auto& m : State::monitorState()->monitors())
        m->m_scheduledRecalc = true;

    // The pass belongs to the frame's context now, so there is no plugin-held pass
    // to clean: an element added by this bar is released with the frame that drew
    // it, and nothing of ours survives the unload.

    Desktop::Rule::windowEffects()->unregisterEffect(g_pGlobalState->barColorRuleIdx);
    Desktop::Rule::windowEffects()->unregisterEffect(g_pGlobalState->titleColorRuleIdx);
    Desktop::Rule::windowEffects()->unregisterEffect(g_pGlobalState->nobarRuleIdx);
    Desktop::Rule::windowEffects()->unregisterEffect(g_pGlobalState->alwaysTabbarRuleIdx);
    Desktop::Rule::windowEffects()->unregisterEffect(g_pGlobalState->compactTabsRuleIdx);
}
