#include "barDeco.hpp"

#include <hyprland/src/Compositor.hpp>
#include <hyprland/src/desktop/state/FocusState.hpp>
#include <hyprland/src/desktop/state/WindowState.hpp>
#include <hyprland/src/desktop/state/LayerState.hpp>
#include <hyprland/src/desktop/state/ViewHitTester.hpp>
#include <hyprland/src/desktop/view/window/Window.hpp>
#include "compat.hpp"
#include <hyprland/src/desktop/view/window/WindowGroupMembership.hpp>

#include <hyprland/src/desktop/view/Group.hpp>
#include <hyprland/src/desktop/view/LayerSurface.hpp>
#include <hyprland/src/helpers/MiscFunctions.hpp>
#include <hyprland/src/managers/SeatManager.hpp>
// 0.57 posts IPC events through the socket-2 interface; the event
// manager that used to carry them is gone.
#include <hyprland/src/ipc/s2/S2.hpp>
// 0.57: the keybind manager's dispatcher table is gone. Actions are typed calls
// (Config::Actions::*), a drag is the layout manager's drag target, and a button
// command is the supplementary executor.
#include <hyprland/src/layout/LayoutManager.hpp>
#include <hyprland/src/config/shared/actions/ConfigActions.hpp>
#include <hyprland/src/config/supplementary/executor/Executor.hpp>
#include <hyprland/src/managers/input/InputManager.hpp>
#include <hyprland/src/managers/fullscreen/FullscreenController.hpp>
#include <hyprland/src/render/Renderer.hpp>
#include <hyprland/src/config/ConfigManager.hpp>
#include <hyprland/src/config/shared/animation/AnimationTree.hpp>
#include <hyprland/src/config/shared/parserUtils/ParserUtils.hpp>
#include <hyprland/src/config/supplementary/executor/Executor.hpp>
#include <hyprland/src/config/shared/actions/ConfigActions.hpp>
#include <hyprland/src/animation/AnimationManager.hpp>
#include <hyprland/src/protocols/LayerShell.hpp>
#include <hyprland/src/event/EventBus.hpp>
#include <hyprland/src/layout/LayoutManager.hpp>
#include <hyprland/src/render/OpenGL.hpp>
#include <hyprland/src/state/MonitorState.hpp>

#include "globals.hpp"
#include "dragSession.hpp"
#include "snap.hpp"
#include "titlebarGate.hpp"
#include "BarPassElement.hpp"

#include <algorithm>
#include <climits>
#include <string_view>
#include <cmath>
#include <algorithm>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <format>
#include <unordered_map>
#include <vector>

// What each bar last published to $XDG_RUNTIME_DIR/omarchy-x-mode.tab-textures:
// the size of its tab title-texture cache at the last write (see renderTabs, and
// m_tabTexs in barDeco.hpp). A scenario reads that file to see the cache grow, so
// it has to be one number and not one per bar; renderTabs only writes when its
// bar's number changes, which leaves the file showing the bar that last moved.
// Kept here rather than on the bar so the observation needs no new member there.
// What each bar last published: the size of its texture cache and the tab title it
// drew for it. The title is part of it because the count alone is an event, not a
// state: a scenario that clears the file and then retitles a tab to the same number
// of tabs never saw a write, and read "the plugin published nothing" -- which says
// nothing about whether the bar rendered (one full run failed exactly that way,
// while the group was two windows and the title loop had reached its end).
struct STabTexPublished {
    size_t      count = 0;
    std::string title;
};
static std::unordered_map<const CHyprBar*, STabTexPublished> g_tabTexCounts;

// One physical mouse press is delivered to every bar. Record which press we
// already handled so a later bar cannot act on the same click (see
// onMouseButton).
static uint32_t g_lastPressTime   = 0;
static uint32_t g_lastPressButton = 0;
static uint64_t g_launchSeq       = 0;

// The seq already in the command file. The file outlives this counter: a config
// reload (a new Hyprland, a plugin unload/load) starts g_launchSeq at zero while
// the leftover still holds the last seq the dock adopted at startup. Reusing
// that number is not a second write to the dock -- it is the same one, and its
// dedupe drops the click: the + would do nothing at all.
static uint64_t writtenSeq(const std::string& path) {
    FILE* file = std::fopen(path.c_str(), "r");
    if (!file)
        return 0;
    char     line[128] = {};
    uint64_t seq       = 0;
    if (std::fgets(line, sizeof(line), file) != nullptr) {
        const char* space = std::strrchr(line, ' ');
        if (space != nullptr)
            seq = std::strtoull(space + 1, nullptr, 10);
    }
    std::fclose(file);
    return seq;
}

// Tabbar +: the dock is the pack's one launcher (New Window action / gtk-launch).
// Same pattern as the snap preview: a command file plus an IPC event so a missed
// inotify still fires. The seq makes a second + of the same class a new write.
static void requestLaunch(const std::string& cls) {
    if (cls.empty())
        return;
    const char* runtime = std::getenv("XDG_RUNTIME_DIR");
    const auto  path    = std::format("{}/omarchy-x-mode-launch.cmd", runtime && *runtime ? runtime : "/tmp");
    g_launchSeq         = std::max(g_launchSeq, writtenSeq(path)) + 1;
    const auto seq  = g_launchSeq;
    const auto line = std::format("launch {} {}", cls, seq);
    // Said out loud as well: a scenario that clicks + and sees no window reads
    // the same whether the click never arrived or the file never landed.
    Log::logger->log(Log::DEBUG, std::format("[hyprbars] tab +: {} seq {}", cls, seq));
    writeStateFile(path, line + "\n");
        IPC::Socket2::sock()->postEvent({.event = "xmodelaunch", .data = line});
}

using namespace Render::GL;

bool holdUnderFullscreen(PHLWINDOW w) {
    if (!w || !w->m_workspace)
        return false;

    // covering=true: the window that currently owns the workspace, not a
    // fullscreen state remembered on some other target.
    const auto FS = Fullscreen::controller()->getFullscreenWindow(w->m_workspace, true);
    if (!FS || FS == w)
        return false;
    if (FS->grouping().group() && FS->grouping().group()->has(w))
        return false;
    // A pinned window is above fullscreen by design (CWindow::isAllowedOverFullscreen)
    // and updateFullscreenInputState leaves it unblocked, so forcing the fade
    // below would only hide a window that still takes input. Upstream's own
    // fullscreen fade skips pinned windows the same way.
    if (HB::pinned(w))
        return false;

    // WindowState::raise sets this true, and so does focusing a floating
    // window while another is fullscreen. Either one draws w on top and gives
    // it input. Put the flag, the fade and the input block back.
    const bool focused = Desktop::focusState()->window() == w;
    HB::setAllowedOverFullscreen(w, false);
    w->updateFullscreenInputState();
    *w->alpha()[Desktop::View::WINDOW_ALPHA_FULLSCREEN] = 0.F;
    g_pHyprRenderer->damageWindow(w);

    // Blocking input unfocuses w. fullWindowFocus on the way back would lift
    // the next floating window over the fullscreen one again.
    if (focused && Desktop::focusState()->window() != FS)
        Desktop::focusState()->rawWindowFocus(FS, Desktop::FOCUS_REASON_SWITCH_TO_WINDOW_SOFT);
    return true;
}

// The pack's tag and Omarchy's floating-workspace tag each draw a bar (see
// titlebarGate.hpp). A tiled or scrolling workspace carries neither, so nothing
// is reserved above the window and the layout gets the whole box.
static bool onXmodeWorkspace(PHLWINDOW w) {
    return wantsTitlebarWindow(w);
}

// Hyprland's CWindowState::moveToZ lifts the whole X11 transient stack when it
// raises a window, and on Wayland only the window itself. A Wayland dialog is a
// toplevel with a parent -- the parent is what makes it float, and what makes
// hyprbars.groupable refuse it a tab -- so raising the window it opened from
// draws that parent over its own dialog: Geary's Accounts window sat behind the
// window it belongs to. The pack keeps modal blocking off (a click on the parent
// has to stay on the parent), so the raise is what decides the order: after w is
// raised, its mapped children on the same workspace go back above it, deepest
// last, and a dialog the client opened from w stays where a dialog belongs. The
// workspace has to match: lifting a child that was moved away would reorder a
// workspace nobody raised anything on.
static void raiseChildren(PHLWINDOW w, int depth) {
    if (!w || depth > 4)
        return;

    // Collect first: raise() rotates the window list, so a range-for over the
    // list while raising it would be reading a list that moves.
    std::vector<PHLWINDOW> children;
    for (const auto& other : Desktop::windowState()->windows()) {
        if (other && other != w && HB::mapped(other) && !other->isHidden() && other->m_workspace == w->m_workspace && HB::parentOf(other) == w)
            children.emplace_back(other);
    }
    for (const auto& child : children) {
        if (holdUnderFullscreen(child))
            continue;
        Desktop::windowState()->raise(child);
        raiseChildren(child, depth + 1);
    }
}

bool raiseFloating(PHLWINDOW w) {
    if (!w || !w->isFloating())
        return true; // nothing to raise; the caller may still focus it
    if (holdUnderFullscreen(w))
        return false;
    Desktop::windowState()->raise(w);
    raiseChildren(w, 0);
    return true;
}

void raiseAndFocus(PHLWINDOW w) {
    if (!w)
        return;
    // rawWindowFocus, not fullWindowFocus: the latter lifts a floating window
    // over a covering fullscreen one on its own, which is the fight
    // holdUnderFullscreen exists to stop.
    if (raiseFloating(w) && Desktop::focusState()->window() != w)
        Desktop::focusState()->rawWindowFocus(w, Desktop::FOCUS_REASON_CLICK);
}

void keepGroupFocusOnClose(PHLWINDOW w) {
    if (!w)
        return;

    const auto GROUP = w->grouping().group();
    if (!GROUP || GROUP->size() <= 1 || GROUP->current() != w)
        return;

    GROUP->moveCurrent(false); // previous tab
    if (const auto CUR = GROUP->current(); CUR) {
        // A hold moves focus to the fullscreen window and hides CUR; focusing
        // CUR here would fight that and land on something invisible and input
        // blocked, because rawWindowFocus skips the fullscreen guard.
        if (raiseFloating(CUR) && Desktop::focusState()->window() != CUR)
            Desktop::focusState()->rawWindowFocus(CUR, Desktop::FOCUS_REASON_CLICK);
    }
}

static CHyprColor configColor(Config::INTEGER color) {
    return CHyprColor{static_cast<uint64_t>(color)};
}

CHyprBar::CHyprBar(PHLWINDOW pWindow) : IHyprWindowDecoration(pWindow) {
    m_pWindow = pWindow;

    const auto PMONITOR         = pWindow->m_monitor.lock();
    PMONITOR->m_scheduledRecalc = true;

    // button events
    m_pMouseButtonCallback = Event::bus()->m_events.input.mouse.button.listen([&](IPointer::SButtonEvent e, Event::SCallbackInfo& info) { onMouseButton(info, e); });
    m_pTouchDownCallback   = Event::bus()->m_events.input.touch.down.listen([&](ITouch::SDownEvent e, Event::SCallbackInfo& info) { onTouchDown(info, e); });
    m_pTouchUpCallback     = Event::bus()->m_events.input.touch.up.listen([&](ITouch::SUpEvent e, Event::SCallbackInfo& info) { onTouchUp(info, e); });

    // move events
    m_pTouchMoveCallback = Event::bus()->m_events.input.touch.motion.listen([&](ITouch::SMotionEvent e, Event::SCallbackInfo& info) { onTouchMove(info, e); });
    m_pMouseMoveCallback = Event::bus()->m_events.input.mouse.move.listen([&](Vector2D c, Event::SCallbackInfo& info) { onMouseMove(c); });

    Animation::mgr()->createAnimation(configColor(g_pGlobalState->config.barColor->value()), m_cRealBarColor, Config::animationTree()->getAnimationPropertyConfig("border"),
                                      pWindow, AVARDAMAGE_NONE);
    m_cRealBarColor->setUpdateCallback([&](auto) { damageEntire(); });
}

CHyprBar::~CHyprBar() {
    std::erase(g_pGlobalState->bars, m_self);
}

bool CHyprBar::grouped() {
    const auto PWINDOW = m_pWindow.lock();
    return PWINDOW && PWINDOW->grouping().group() && PWINDOW->grouping().group()->size() > 0;
}

bool CHyprBar::alwaysTabbar() {
    const auto PWINDOW = m_pWindow.lock();
    if (!PWINDOW || !PWINDOW->m_ruleApplicator || !g_pGlobalState)
        return false;
    return PWINDOW->m_ruleApplicator->m_otherProps.props.contains(g_pGlobalState->alwaysTabbarRuleIdx);
}

bool CHyprBar::compactTabs() {
    return Snap::compactTabs(m_pWindow.lock());
}

bool CHyprBar::wantsTabbar() {
    return grouped() || alwaysTabbar();
}

int CHyprBar::extraTabHeight() {
    return (wantsTabbar() && !compactTabs()) ? tabHeight() : 0;
}

int CHyprBar::tabHeight() {
    return g_pGlobalState->config.tabHeight->value();
}

bool CHyprBar::groupCurrent() {
    const auto PWINDOW = m_pWindow.lock();
    if (!PWINDOW || !PWINDOW->grouping().group())
        return true;
    return PWINDOW == PWINDOW->grouping().group()->current();
}

SDecorationPositioningInfo CHyprBar::getPositioningInfo() {
    const auto                 PWINDOW    = m_pWindow.lock();
    const auto                 HEIGHT     = titlebarHeight(PWINDOW);
    const auto                 ENABLED    = g_pGlobalState->config.enabled->value() && xModeEnabled() && onXmodeWorkspace(PWINDOW);
    const auto                 PRECEDENCE = g_pGlobalState->config.barPrecedenceOverBorder->value();
    // Reserve the tabbar for every group member, not only the current one: the
    // positioner caches these extents and its fast path never recomputes them
    // when the group's current tab changes, so gating on groupCurrent() left the
    // newly-current bar with a stale, zero-height box and it vanished until
    // something forced a full recalc (a new tab, a shadow, ...). Only the current
    // member paints (draw() still checks groupCurrent()); the reserved space is
    // shared by the whole group anyway.
    const auto                 TOTAL      = HEIGHT + extraTabHeight();

    SDecorationPositioningInfo info;
    info.policy         = m_hidden ? DECORATION_POSITION_ABSOLUTE : DECORATION_POSITION_STICKY;
    info.edges          = DECORATION_EDGE_TOP;
    info.priority       = PRECEDENCE ? 10005 : 5000;
    info.reserved       = true;
    info.desiredExtents = {{0, (m_hidden || !ENABLED) ? 0 : TOTAL}, {0, 0}};
    return info;
}

void CHyprBar::onPositioningReply(const SDecorationPositioningReply& reply) {
    if (reply.assignedGeometry.size() != m_bAssignedBox.size())
        m_bWindowSizeChanged = true;

    m_bAssignedBox = reply.assignedGeometry;
}

std::string CHyprBar::getDisplayName() {
    return "Hyprbar";
}

bool CHyprBar::inputIsValid() {
    if (m_hidden || !xModeEnabled() || !onXmodeWorkspace(m_pWindow.lock()))
        return false;

    if (g_pSeatManager->m_seatGrab && !g_pSeatManager->m_seatGrab->accepts(m_pWindow->wlSurface()->resource()))
        return false;

    const auto MOUSE    = g_pInputManager->getMouseCoordsInternal();
    auto       PMONITOR = Desktop::focusState()->monitor();

    if (!PMONITOR)
        return false;

    Desktop::CViewHitTester hitTester{*Desktop::viewState()};

    const auto              WINDOWATCURSOR = hitTester.windowAt(MOUSE, Desktop::View::RESERVED_EXTENTS | Desktop::View::INPUT_EXTENTS | Desktop::View::ALLOW_FLOATING);

    // Only the bar of the window actually under the cursor may handle input.
    // Upstream also accepted the focused window even when the cursor was over a
    // different window, so with overlapping floating windows a click on the top
    // window's tabbar was handled by the focused (behind) window too.
    if (WINDOWATCURSOR != m_pWindow)
        return false;

    PHLLS    foundSurface = nullptr;
    Vector2D surfaceCoords;

    // Check Top Layer
    hitTester.layerSurfaceAt(MOUSE, &PMONITOR->m_layerSurfaceLayers[ZWLR_LAYER_SHELL_V1_LAYER_TOP], &surfaceCoords, &foundSurface);
    if (foundSurface)
        return false;

    // Check Overlay Layer
    hitTester.layerSurfaceAt(MOUSE, &PMONITOR->m_layerSurfaceLayers[ZWLR_LAYER_SHELL_V1_LAYER_OVERLAY], &surfaceCoords, &foundSurface);
    if (foundSurface)
        return false;

    return true;
}

void CHyprBar::onMouseButton(Event::SCallbackInfo& info, IPointer::SButtonEvent e) {
    if (e.state != WL_POINTER_BUTTON_STATE_PRESSED) {
        // A fresh press may be handled again.
        g_lastPressTime   = 0;
        g_lastPressButton = 0;
        // Always finish if we cancelled the down (titlebar click/drag), even
        // when the cursor is now over a layer surface. The drag session itself
        // also ends on any mouse-up, so snap still runs if focus moved away.
        if (m_bDraggingThis || m_bDragPending || m_bCancelledDown)
            handleUpEvent(info);
        else if (inputIsValid())
            handleUpEvent(info);
        return;
    }

    // A single physical press reaches every bar. Only the first bar that can
    // handle it (the window actually under the cursor) may act: otherwise
    // handling it can change focus/stacking, a later bar then becomes valid for
    // the very same click and steals it (e.g. clicking a foot tab focused
    // chromium).
    if (g_lastPressTime == e.timeMs && g_lastPressButton == e.button)
        return;

    if (!inputIsValid())
        return;

    g_lastPressTime   = e.timeMs;
    g_lastPressButton = e.button;
    handleDownEvent(info, std::nullopt, e.button);
}

void CHyprBar::onTouchDown(Event::SCallbackInfo& info, ITouch::SDownEvent e) {
    // Don't do anything if you're already grabbed a window with another finger
    if (!inputIsValid() || e.touchID != 0)
        return;

    handleDownEvent(info, e);
}

void CHyprBar::onTouchUp(Event::SCallbackInfo& info, ITouch::SUpEvent e) {
    if (!m_bDragPending || !m_bTouchEv || e.touchID != m_touchId)
        return;

    handleUpEvent(info);
}

void CHyprBar::onMouseMove(Vector2D coords) {
    // ensure proper redraws of button icons on hover when using hardware cursors
    if (g_pGlobalState->config.iconOnHover->value())
        damageOnButtonHover();

    if (m_bTouchEv || !validMapped(m_pWindow) || m_touchId != 0)
        return;

    if (m_bDragPending) {
        m_bDragPending = false;
        handleMovement();
    }

    if (m_bTabDragPending)
        updateTabDrag(coords);

    // Mouse titlebar drag is driven by CDragSession (global mouse-move listener)
    // so it keeps going if focus or the pointer leaves this bar. Touch still
    // uses the per-bar path below.
    if (m_bDraggingThis && m_bTouchEv)
        moveDragWindow(coords);
}

void CHyprBar::onTouchMove(Event::SCallbackInfo& info, ITouch::SMotionEvent e) {
    if (!m_bDragPending || !m_bTouchEv || !validMapped(m_pWindow) || e.touchID != m_touchId)
        return;

    const auto PWINDOW = m_pWindow.lock();

    auto PMONITOR     = m_pWindow->m_monitor.lock();
    PMONITOR          = PMONITOR ? PMONITOR : Desktop::focusState()->monitor();
    const auto COORDS = Vector2D(PMONITOR->m_position.x + e.pos.x * PMONITOR->m_size.x, PMONITOR->m_position.y + e.pos.y * PMONITOR->m_size.y);

    if (!m_bDraggingThis) {
        // Initial setup for dragging a window.
        (void)Config::Actions::floatWindow(Config::Actions::eTogglableAction::TOGGLE_ACTION_ENABLE, PWINDOW);
        // resize to half the monitor: "exact 50% 50%" was relative to the output
        (void)Config::Actions::resize(PMONITOR->m_size * 0.5, false, PWINDOW);
        // pin it so you can change workspaces while dragging a window
        (void)Config::Actions::pinWindow(Config::Actions::eTogglableAction::TOGGLE_ACTION_ENABLE, PWINDOW);
    }
    (void)Config::Actions::move(Vector2D{(int)(COORDS.x - (assignedBoxGlobal().w / 2)), (int)COORDS.y}, false, PWINDOW);
    m_bDraggingThis = true;
}

// Omarchy's floating buttons name the window as %WINDOW% (address:0x…, the
// same text hyprctl prints). Left as written, the command asks for a window
// that does not exist, so close, maximize and minimize all do nothing.
static std::string commandForWindow(const std::string& cmd, PHLWINDOW w) {
    constexpr std::string_view token = "%WINDOW%";
    if (!w || cmd.find(token) == std::string::npos)
        return cmd;

    const auto address = std::format("0x{:x}", reinterpret_cast<uintptr_t>(w.get()));
    std::string out;
    out.reserve(cmd.size() + address.size());
    for (std::size_t from = 0;;) {
        const auto at = cmd.find(token, from);
        if (at == std::string::npos) {
            out.append(cmd, from, std::string::npos);
            break;
        }
        out.append(cmd, from, at - from);
        out += address;
        from = at + token.size();
    }
    return out;
}

void CHyprBar::handleDownEvent(Event::SCallbackInfo& info, std::optional<ITouch::SDownEvent> touchEvent, uint32_t button) {
    m_bTouchEv = touchEvent.has_value();
    if (m_bTouchEv)
        m_touchId = touchEvent.value().touchID;

    const auto PWINDOW = m_pWindow.lock();

    auto       COORDS = cursorRelativeToBar();
    if (m_bTouchEv) {
        ITouch::SDownEvent e        = touchEvent.value();
        PHLMONITOR         PMONITOR = nullptr;
        for (auto& m : State::monitorState()->monitors()) {
            if (m->m_name == (!e.device->m_boundOutput.empty() ? e.device->m_boundOutput : "")) {
                PMONITOR = m;
                break;
            }
        }
        PMONITOR = PMONITOR ? PMONITOR : Desktop::focusState()->monitor();
        COORDS   = Vector2D(PMONITOR->m_position.x + e.pos.x * PMONITOR->m_size.x, PMONITOR->m_position.y + e.pos.y * PMONITOR->m_size.y) - assignedBoxGlobal().pos();
    }

    const auto PWINFORSTYLE     = m_pWindow.lock();
    const auto HEIGHT           = titlebarHeight(PWINFORSTYLE);
    const auto BARBUTTONPADDING = titlebarButtonPadding(PWINFORSTYLE);
    const auto BARPADDING       = titlebarPadding(PWINFORSTYLE);
    const auto ALIGNBUTTONS     = titlebarButtonsAlign(PWINFORSTYLE);
    const auto ON_DOUBLE_CLICK  = titlebarDoubleClick(PWINFORSTYLE);

    const bool BUTTONSRIGHT = ALIGNBUTTONS != "left";

    if (!VECINRECT(COORDS, 0, 0, assignedBoxGlobal().w, HEIGHT + extraTabHeight() - 1)) {

        if (m_bDraggingThis) {
            // The start of a drag floated *and* pinned the bar's window; both come
            // off here, as they do in the release path above -- this branch untiled
            // it and left it pinned forever.
            if (m_bTouchEv) {
                (void)Config::Actions::floatWindow(Config::Actions::eTogglableAction::TOGGLE_ACTION_DISABLE, PWINDOW);
                (void)Config::Actions::pinWindow(Config::Actions::eTogglableAction::TOGGLE_ACTION_DISABLE, PWINDOW);
            }
            g_layoutManager->beginDragTarget(PWINDOW->layoutTarget(), MBIND_MOVE);
            Log::logger->log(Log::DEBUG, std::format("[hyprbars] Dragging ended on {:x}", (uintptr_t)PWINDOW.get()));
        }

        m_bDraggingThis = false;
        m_bDragPending  = false;
        m_bDragActive   = false;
        m_bTouchEv      = false;
        return;
    }

    // Dismiss dropdowns / popups: clicking on the window decoration should close
    // any open menus / xdg_popups immediately.
    g_pSeatManager->setGrab(nullptr);

    // Custom tabbar: handle a tab click before focusing the window, so a tab
    // switch is a single focus change (to the target) instead of focusing the
    // current window first and then the target (which flashes two borders).
    bool      closeHit = false;
    const int TAB      = tabAt(COORDS, closeHit);
    if (TAB == -2 && (m_bTouchEv || button == 272)) {
        info.cancelled   = true;
        m_bCancelledDown = true;
        std::string cls = HB::initialAppID(PWINDOW).empty() ? HB::appID(PWINDOW) : HB::initialAppID(PWINDOW);
        if (!cls.empty()) {
            requestLaunch(cls);
        }
        return;
    }
    if (TAB >= 0 && (m_bTouchEv || button == 272)) {
        info.cancelled   = true;
        m_bCancelledDown = true;
        Log::logger->log(Log::DEBUG, std::format("[hyprbars] tab click: {} on {:x}", TAB, (uintptr_t)PWINDOW.get()));
        PHLWINDOW target;
        if (PWINDOW->grouping().group()) {
            const auto MEMBERS = PWINDOW->grouping().group()->windows();
            if (TAB < (int)MEMBERS.size())
                target = MEMBERS[TAB].lock();
        } else if (TAB == 0)
            target = PWINDOW;
        if (target) {
            if (closeHit) {
                // Just close: the window.close listener keeps focus and stacking
                // in the group (keepGroupFocusOnClose).
                (void)Config::Actions::closeWindow(target);
            } else if (PWINDOW->grouping().group() && PWINDOW->grouping().group()->size() > 1) {
                // Don't switch yet: a small move turns this into a reorder. The
                // switch happens on release if the pointer never left the tab.
                m_bTabDragPending = true;
                m_bTabDragging    = false;
                m_iTabDragFrom    = TAB;
                m_iTabDragOver    = TAB;
                m_tabDragStart    = g_pInputManager->getMouseCoordsInternal();
            } else {
                // A lone tab (alwaysTabbar, or compact in the titlebar) used to
                // swallow the click: TAB >= 0 returned without focusing or
                // raising, so a window behind another app stayed behind. The
                // titlebar and the content already raise; the tab has to as well.
                if (Desktop::focusState()->window() != target)
                    Desktop::focusState()->rawWindowFocus(target, Desktop::FOCUS_REASON_CLICK);
                raiseFloating(target);
            }
        }
        return;
    }

    // rawWindowFocus, and only when the window is not already focused. fullWindowFocus
    // re-runs activation even for the focused window, so clicking the bar of the
    // front window (Zed's title bar, for one) dropped and restored focus and the
    // app dimmed its own bar for a frame. The tab path above focuses exactly once.
    //
    // Changed in 0e460f4. Before that this was unconditional:
    //   Desktop::focusState()->fullWindowFocus(PWINDOW, Desktop::FOCUS_REASON_CLICK);
    // It had been that way since the first commit (ac899f9); the other two focus
    // sites in this file (tab arrows, tab release) already used rawWindowFocus.
    // The switch did not fix the dim, so reverting it is safe but won't either.
    if (Desktop::focusState()->window() != PWINDOW)
        Desktop::focusState()->rawWindowFocus(PWINDOW, Desktop::FOCUS_REASON_CLICK);

    raiseFloating(PWINDOW);

    info.cancelled   = true;
    m_bCancelledDown = true;

    // Right-click (and anything but left / touch) focuses and raises, but must
    // not start a drag: the session only ends on button 272, so RMB would keep
    // the window glued to the cursor until the next LMB.
    if (!m_bTouchEv && button != 272)
        return;

    if (doButtonPress(BARPADDING, BARBUTTONPADDING, HEIGHT, COORDS, BUTTONSRIGHT))
        return;

    if (!ON_DOUBLE_CLICK.empty() &&
        std::chrono::duration_cast<std::chrono::milliseconds>(Time::steadyNow() - m_lastMouseDown).count() < 400 /* Arbitrary delay I found suitable */) {
        Config::Supplementary::executor()->spawn(commandForWindow(ON_DOUBLE_CLICK, PWINDOW));
        m_bDragPending = false;
    } else {
        m_lastMouseDown = Time::steadyNow();
        if (m_bTouchEv)
            m_bDragPending = true;
        else if (g_pDragSession)
            g_pDragSession->begin(PWINDOW);
    }
}

void CHyprBar::handleUpEvent(Event::SCallbackInfo& info) {
    if (m_bTabDragPending) {
        // Released without ever crossing the drag threshold: it was a click, so
        // switch to the tab that was pressed. A reorder already happened live.
        const auto PWINDOW = m_pWindow.lock();
        if (!m_bTabDragging && PWINDOW && PWINDOW->grouping().group()) {
            const auto MEMBERS = PWINDOW->grouping().group()->windows();
            if (m_iTabDragFrom >= 0 && m_iTabDragFrom < (int)MEMBERS.size()) {
                if (const auto target = MEMBERS[m_iTabDragFrom].lock()) {
                    if (target != PWINDOW->grouping().group()->current())
                        PWINDOW->grouping().group()->setCurrent(target);
                    if (Desktop::focusState()->window() != target)
                        Desktop::focusState()->rawWindowFocus(target, Desktop::FOCUS_REASON_CLICK);
                    raiseFloating(target);
                }
            }
        }
        m_bTabDragPending = false;
        m_bTabDragging    = false;
        m_iTabDragFrom    = -1;
        m_iTabDragOver    = -1;
        info.cancelled    = true;
        m_bCancelledDown  = false;
        m_bTouchEv        = false;
        return;
    }

    if (m_pWindow.lock() != Desktop::focusState()->window() && !m_bDraggingThis && !m_bCancelledDown && !m_bDragPending)
        return;

    if (m_bCancelledDown)
        info.cancelled = true;

    m_bCancelledDown = false;

    if (m_bDraggingThis) {
        g_layoutManager->endDragTarget();
        m_bDraggingThis = false;
        m_bDragActive   = false;
        // The window this bar belongs to, not the active one: a drag can end after
        // the focus moved, and then the active-window form untiled a stranger while
        // the dragged window kept the float and pin the start of the drag gave it.
        if (m_bTouchEv) {
            const auto DRAGGED = m_pWindow.lock();
            (void)Config::Actions::floatWindow(Config::Actions::eTogglableAction::TOGGLE_ACTION_DISABLE, DRAGGED);
            (void)Config::Actions::pinWindow(Config::Actions::eTogglableAction::TOGGLE_ACTION_DISABLE, DRAGGED);
        }

        Log::logger->log(Log::DEBUG, std::format("[hyprbars] Dragging ended on {:x}", (uintptr_t)m_pWindow.lock().get()));
    }

    m_bDragPending = false;
    m_bTouchEv     = false;
    m_touchId      = 0;
}

void CHyprBar::handleMovement() {
    // Touch path only. Mouse titlebar drag is CDragSession (global listeners).
    m_bDraggingThis   = true;
    m_bDragActive     = false;
    m_dragStartCursor = g_pInputManager->getMouseCoordsInternal();
    Log::logger->log(Log::DEBUG, std::format("[hyprbars] Dragging initiated on {:x}", (uintptr_t)m_pWindow.lock().get()));
    return;
}

void CHyprBar::moveDragWindow(const Vector2D& coords) {
    static auto PDRAGTHRESHOLD = CConfigValue<Config::INTEGER>("binds:drag_threshold");

    const auto PWINDOW = m_pWindow.lock();
    // Group target owns the geometry; move it, not the window target.
    const auto TARGET = PWINDOW->layoutTarget();
    if (!PWINDOW || !TARGET || !TARGET->floating())
        return;

    // ignore the first few pixels of motion (like Hyprland's drag threshold),
    // then re-anchor so the window does not jump.
    if (!m_bDragActive) {
        if (std::abs(coords.x - m_dragStartCursor.x) < *PDRAGTHRESHOLD && std::abs(coords.y - m_dragStartCursor.y) < *PDRAGTHRESHOLD)
            return;
        m_bDragActive   = true;
        m_dragAnchor    = coords;
        m_dragWindowPos = TARGET->position().pos();
        return;
    }

    const auto DELTA  = coords - m_dragAnchor;
    auto       newPos = m_dragWindowPos + DELTA;

    const auto MON = PWINDOW->m_monitor.lock();
    if (MON) {
        const auto TOP    = MON->m_reservedArea.top();
        const auto CHROME = (double)Snap::chromeH(PWINDOW);
        const auto LIMIT  = TOP + (double)Snap::border(PWINDOW);
        if (newPos.y - CHROME < LIMIT)
            newPos.y = LIMIT + CHROME;
    }

    Snap::moveDrag(PWINDOW, newPos);
}

bool CHyprBar::doButtonPress(Config::INTEGER barPadding, Config::INTEGER barButtonPadding, Config::INTEGER barHeight, Vector2D COORDS, const bool BUTTONSRIGHT) {
    //check if on a button
    float offset = barPadding;

    for (auto& b : titlebarButtons(m_pWindow.lock())) {
        const auto BARBUF     = Vector2D{(int)assignedBoxGlobal().w, barHeight};
        Vector2D   currentPos = Vector2D{(BUTTONSRIGHT ? BARBUF.x - barButtonPadding - b.size - offset : offset), (BARBUF.y - b.size) / 2.0}.floor();

        if (VECINRECT(COORDS, currentPos.x, currentPos.y, currentPos.x + b.size + barButtonPadding, currentPos.y + b.size)) {
        {
            const auto CMD = commandForWindow(b.cmd, m_pWindow.lock());
            Log::logger->log(Log::DEBUG, std::format("[hyprbars] button spawn '{}'", CMD));
            Config::Supplementary::executor()->spawn(CMD);
        }
            return true;
        }

        offset += barButtonPadding + b.size;
    }
    return false;
}

void CHyprBar::renderBarTitle(Render::CRenderContext& ctx, const Vector2D& bufferSize, const float scale) {
    const auto PWINDOW          = m_pWindow.lock();
    const auto COLORVAL         = titlebarTextColor(PWINDOW);
    const auto SIZE             = omarchyTitlebarWindow(PWINDOW) ? g_pGlobalState->omarchy.textSize : g_pGlobalState->config.barTextSize->value();
    const auto WEIGHT           = g_pGlobalState->config.barTextWeight->value();
    const auto FONT             = omarchyTitlebarWindow(PWINDOW) ? g_pGlobalState->omarchy.textFont : g_pGlobalState->config.barTextFont->value();
    const auto ALIGN            = titlebarTextAlign(PWINDOW);
    const auto BARPADDING       = titlebarPadding(PWINDOW);
    const auto BARBUTTONPADDING = titlebarButtonPadding(PWINDOW);

    float      buttonSizes = BARBUTTONPADDING;
    for (auto& b : titlebarButtons(PWINDOW)) {
        buttonSizes += b.size + BARBUTTONPADDING;
    }

    const int  scaledSize        = std::round(SIZE * scale);
    const auto scaledButtonsSize = buttonSizes * scale;
    const auto scaledBarPadding  = BARPADDING * scale;
    const int  paddingTotal      = scaledBarPadding * 2 + scaledButtonsSize + (ALIGN != "left" ? scaledButtonsSize : 0);
    const int  maxWidth          = std::clamp(static_cast<int>(bufferSize.x - paddingTotal), 0, INT_MAX);

    if (m_szLastTitle.empty() || maxWidth < 1) {
        m_pTextTex = nullptr;
        return;
    }

    const CHyprColor COLOR = m_bForcedTitleColor.value_or(COLORVAL);
    m_pTextTex             = g_pHyprRenderer->renderText(m_szLastTitle, COLOR, scaledSize, false, FONT, maxWidth, WEIGHT.m_value);
}

size_t CHyprBar::getVisibleButtonCount(Config::INTEGER barButtonPadding, Config::INTEGER barPadding, const Vector2D& bufferSize, const float scale) {
    float  availableSpace = bufferSize.x - barPadding * scale * 2;
    size_t count          = 0;

    for (const auto& button : titlebarButtons(m_pWindow.lock())) {
        const float buttonSpace = (button.size + barButtonPadding) * scale;
        if (availableSpace >= buttonSpace) {
            count++;
            availableSpace -= buttonSpace;
        } else
            break;
    }

    return count;
}

void CHyprBar::renderBarButtons(Render::CRenderContext& ctx, CBox* barBox, const float scale, const float a) {
    const auto PWINDOW          = m_pWindow.lock();
    const auto BARBUTTONPADDING = titlebarButtonPadding(PWINDOW);
    const auto BARPADDING       = titlebarPadding(PWINDOW);
    const auto ALIGNBUTTONS     = titlebarButtonsAlign(PWINDOW);
    const auto INACTIVECOLOR    = g_pGlobalState->config.inactiveButtonColor->value();

    const bool BUTTONSRIGHT    = ALIGNBUTTONS != "left";
    const auto visibleCount    = getVisibleButtonCount(BARBUTTONPADDING, BARPADDING, Vector2D{barBox->w, barBox->h}, scale);
    const bool INVALIDATEICONS = m_bButtonsDirty || m_bWindowSizeChanged;

    auto&      buttons = titlebarButtons(PWINDOW);
    int        offset  = BARPADDING * scale;
    for (size_t i = 0; i < visibleCount; ++i) {
        auto&      button           = buttons[i];
        const auto scaledButtonSize = button.size * scale;
        const auto scaledButtonsPad = BARBUTTONPADDING * scale;

        auto       color = button.bgcol;

        if (INACTIVECOLOR > 0) {
            color = m_bWindowHasFocus ? color : configColor(INACTIVECOLOR);
            if (INVALIDATEICONS && button.userfg && button.iconTex)
                button.iconTex = nullptr;
        }

        color.a *= a;

        CBox buttonBox = {barBox->x + (BUTTONSRIGHT ? barBox->w - offset - scaledButtonSize : offset), barBox->y + (barBox->h - scaledButtonSize) / 2.0, scaledButtonSize,
                          scaledButtonSize};
        buttonBox.round();

        g_pHyprOpenGL->renderRect(ctx, buttonBox, color, {.round = static_cast<int>(std::round(scaledButtonSize / 2.0)), .roundingPower = 2.F});

        offset += scaledButtonsPad + scaledButtonSize;
    }
}

void CHyprBar::renderBarButtonsText(Render::CRenderContext& ctx, CBox* barBox, const float scale, const float a) {
    const auto PWINDOW          = m_pWindow.lock();
    const auto HEIGHT           = titlebarHeight(PWINDOW);
    const auto BARBUTTONPADDING = titlebarButtonPadding(PWINDOW);
    const auto BARPADDING       = titlebarPadding(PWINDOW);
    const auto ALIGNBUTTONS     = titlebarButtonsAlign(PWINDOW);
    const auto ICONONHOVER      = g_pGlobalState->config.iconOnHover->value();

    const bool BUTTONSRIGHT = ALIGNBUTTONS != "left";
    const auto visibleCount = getVisibleButtonCount(BARBUTTONPADDING, BARPADDING, Vector2D{barBox->w, barBox->h}, scale);
    const auto COORDS       = cursorRelativeToBar();

    auto&      buttons      = titlebarButtons(PWINDOW);
    int        offset        = BARPADDING * scale;
    float      noScaleOffset = BARPADDING;

    for (size_t i = 0; i < visibleCount; ++i) {
        auto&      button           = buttons[i];
        const auto scaledButtonSize = button.size * scale;
        const auto scaledButtonsPad = BARBUTTONPADDING * scale;

        // check if hovering here
        const auto BARBUF     = Vector2D{(int)assignedBoxGlobal().w, HEIGHT};
        Vector2D   currentPos = Vector2D{(BUTTONSRIGHT ? BARBUF.x - BARBUTTONPADDING - button.size - noScaleOffset : noScaleOffset), (BARBUF.y - button.size) / 2.0}.floor();
        bool       hovering   = VECINRECT(COORDS, currentPos.x, currentPos.y, currentPos.x + button.size + BARBUTTONPADDING, currentPos.y + button.size);
        noScaleOffset += BARBUTTONPADDING + button.size;

        if ((!button.iconTex || button.iconTex->m_texID == 0) && !button.icon.empty()) {
            // render icon
            auto fgcol = button.userfg ? button.fgcol : (button.bgcol.r + button.bgcol.g + button.bgcol.b < 1) ? CHyprColor(0xFFFFFFFF) : CHyprColor(0xFF000000);

            button.iconTex = g_pHyprRenderer->renderText(button.icon, fgcol, std::round(button.size * 0.62 * scale), false, "sans", scaledButtonSize);
        }

        if (!button.iconTex || button.iconTex->m_texID == 0)
            continue;

        const auto iconX = barBox->x + (BUTTONSRIGHT ? barBox->width - offset - scaledButtonSize / 2.0 : offset + scaledButtonSize / 2.0) - button.iconTex->m_size.x / 2.0;
        const auto iconY = barBox->y + barBox->height / 2.0 - button.iconTex->m_size.y / 2.0;
        CBox       pos   = {iconX, iconY, button.iconTex->m_size.x, button.iconTex->m_size.y};

        if (!ICONONHOVER || (ICONONHOVER && m_iButtonHoverState > 0))
            g_pHyprOpenGL->renderTexture(ctx, button.iconTex, pos, {.a = a});
        offset += scaledButtonsPad + scaledButtonSize;

        bool currentBit = (m_iButtonHoverState & (1 << i)) != 0;
        if (hovering != currentBit) {
            m_iButtonHoverState ^= (1 << i);
            // damage to get rid of some artifacts when icons are "hidden"
            damageEntire();
        }
    }
}

static constexpr double TAB_PLUS_W     = 34.0;
// Positive shifts the + right inside its slot. Tweak this, not the draw math.
static constexpr double TAB_PLUS_NUDGE = 0.0;
static constexpr double TAB_CLOSE_W    = 24.0;
// Chrome-like compact strip (Chromium TabStyle / TabStripLayoutHelper):
// tabs prefer a standard width (~232–240) and do not stretch to fill the bar;
// when they would overflow they shrink equally; leftover after the + is the
// window-drag handle. We also keep TAB_DRAG_MIN px even when the strip is full.
static constexpr double TAB_MAX_W      = 240.0;
static constexpr double TAB_DRAG_MIN   = 72.0;

// + (add) and × (close): same pixel-grid stroke, same size, one midline.
// Arm and thickness stay odd so both arms share one center pixel — an even
// length made the + one pixel longer on one side. The + is a step larger.
static constexpr double TAB_PLUS_ARM  = 9.0;
static constexpr double TAB_CLOSE_ARM = 7.0;

static double tabGlyphMidY(CBox* barBox, double rowY, double rowH, float scale) {
    return std::round(barBox->y + (int)(rowY * scale) + (int)(rowH * scale) / 2.0);
}

static void tabGlyphMetrics(float scale, double logicalArm, int& arm, int& thick) {
    arm   = (int)std::round(logicalArm * scale);
    thick = (int)std::max(1.0, std::round(1.0 * scale));
    if (arm < 1)
        arm = 1;
    if ((arm % 2) == 0)
        arm += 1;
    if ((thick % 2) == 0)
        thick -= 1;
    if (thick < 1)
        thick = 1;
}

static void plotGlyphWalk(Render::CRenderContext& ctx, int x, int y, int thick, const CHyprColor& col) {
    g_pHyprOpenGL->renderRect(ctx, CBox{(double)x, (double)y, 1, (double)thick}, col, {});
}

static void drawTabPlus(Render::CRenderContext& ctx, double cx, double cy, float scale, const CHyprColor& col) {
    int arm = 0, thick = 0;
    tabGlyphMetrics(scale, TAB_PLUS_ARM, arm, thick);
    const int midX = (int)std::round(cx);
    const int midY = (int)std::round(cy);
    g_pHyprOpenGL->renderRect(ctx, CBox{(double)(midX - arm / 2), (double)(midY - thick / 2), (double)arm, (double)thick}, col, {});
    g_pHyprOpenGL->renderRect(ctx, CBox{(double)(midX - thick / 2), (double)(midY - arm / 2), (double)thick, (double)arm}, col, {});
}

static void drawTabClose(Render::CRenderContext& ctx, double cx, double cy, float scale, const CHyprColor& col) {
    int arm = 0, thick = 0;
    tabGlyphMetrics(scale, TAB_CLOSE_ARM, arm, thick);
    const int midX = (int)std::round(cx);
    const int midY = (int)std::round(cy);
    const int half = arm / 2;
    const int o0   = -(thick / 2);
    for (int i = -half; i <= half; ++i) {
        plotGlyphWalk(ctx, midX + i, midY + i + o0, thick, col);
        plotGlyphWalk(ctx, midX + i, midY - i + o0, thick, col);
    }
}

struct TabStrip {
    bool   compact = false;
    int    n       = 0;
    double y       = 0;
    double h       = 0;
    double left    = 0;
    double tabW    = 0;
    double plusX   = 0;
};

static double buttonStripWidth() {
    const auto pad  = g_pGlobalState->config.barPadding->value();
    const auto bpad = g_pGlobalState->config.barButtonPadding->value();
    double     w    = pad;
    for (auto& b : g_pGlobalState->buttons)
        w += b.size + bpad;
    return w;
}

static TabStrip makeTabStrip(PHLWINDOW w, double barW, int barH, int tabH, bool compact) {
    TabStrip s;
    s.n       = w && w->grouping().group() ? (int)w->grouping().group()->windows().size() : 1;
    if (s.n < 1)
        s.n = 1;
    s.compact = compact;
    if (compact) {
        // Mac titlebar: close on the left, tabs, +, then a drag handle.
        const bool   buttonsRight = g_pGlobalState->config.barButtonsAlignment->value() != "left";
        const double strip        = buttonStripWidth();
        const double pad          = g_pGlobalState->config.barPadding->value();
        s.y                       = 0;
        s.h                       = barH;
        s.left                    = buttonsRight ? pad : strip;
        const double rightReserve = (buttonsRight ? strip : 0) + TAB_DRAG_MIN;
        const double avail        = std::max(0.0, barW - s.left - TAB_PLUS_W - rightReserve);
        s.tabW                    = avail / s.n;
        if (s.tabW > TAB_MAX_W)
            s.tabW = TAB_MAX_W;
        s.plusX = s.left + s.tabW * s.n;
    } else {
        s.y     = barH;
        s.h     = tabH;
        s.left  = 0;
        s.tabW  = (barW - TAB_PLUS_W) / s.n;
        s.plusX = barW - TAB_PLUS_W;
    }
    return s;
}

int CHyprBar::tabAt(const Vector2D& coords, bool& closeHit) {
    closeHit = false;
    const auto PWINDOW = m_pWindow.lock();
    if (!PWINDOW || !wantsTabbar())
        return -1;

    const auto HEIGHT = g_pGlobalState->config.barHeight->value();
    const auto W      = assignedBoxGlobal().w;
    if (W < 1)
        return -1;

    const TabStrip s = makeTabStrip(PWINDOW, W, HEIGHT, tabHeight(), compactTabs());
    if (coords.y < s.y || coords.y >= s.y + s.h)
        return -1;

    if (coords.x >= s.plusX && coords.x < s.plusX + TAB_PLUS_W)
        return -2; // + button: open another window of this app

    if (coords.x < s.left || coords.x >= s.plusX || s.tabW < 1)
        return -1;

    int idx = (int)((coords.x - s.left) / s.tabW);
    if (idx < 0)
        idx = 0;
    if (idx >= s.n)
        idx = s.n - 1;

    if (coords.x >= s.left + idx * s.tabW + s.tabW - TAB_CLOSE_W) {
        // With tab_close_active_only the ✕ only acts on the current tab of a
        // focused group; anywhere else the click focuses/switches instead, so it
        // cannot close a tab the user was not looking at.
        if (!g_pGlobalState->config.tabCloseActiveOnly->value()) {
            closeHit = true;
        } else if (PWINDOW == Desktop::focusState()->window()) {
            PHLWINDOW  target;
            if (PWINDOW->grouping().group()) {
                const auto MEMBERS = PWINDOW->grouping().group()->windows();
                if (idx < (int)MEMBERS.size())
                    target = MEMBERS[idx].lock();
            } else if (idx == 0) {
                target = PWINDOW;
            }
            const auto CURRENT = PWINDOW->grouping().group() ? PWINDOW->grouping().group()->current() : PWINDOW;
            if (target && target == CURRENT)
                closeHit = true;
        }
    }
    return idx;
}

void CHyprBar::updateTabDrag(const Vector2D& coords) {
    const auto PWINDOW = m_pWindow.lock();
    if (!PWINDOW || !PWINDOW->grouping().group()) {
        m_bTabDragPending = false;
        return;
    }
    auto& group = PWINDOW->grouping().group();

    static auto PDRAGTHRESHOLD = CConfigValue<Config::INTEGER>("binds:drag_threshold");
    if (!m_bTabDragging) {
        const auto delta = g_pInputManager->getMouseCoordsInternal() - m_tabDragStart;
        if (std::abs(delta.x) <= *PDRAGTHRESHOLD)
            return;
        // swapWithNext / swapWithLast only move the current tab, so the dragged
        // one has to be current before it can walk anywhere.
        if (group->getCurrentIdx() != (size_t)m_iTabDragFrom)
            group->setCurrent((size_t)m_iTabDragFrom);
        m_bTabDragging = true;
    }

    bool      closeHit = false;
    const int over     = tabAt(cursorRelativeToBar(), closeHit);
    if (over < 0 || over == m_iTabDragOver)
        return;

    const int dir = over > m_iTabDragOver ? 1 : -1;
    while (m_iTabDragOver != over) {
        if (dir > 0)
            group->swapWithNext();
        else
            group->swapWithLast();
        m_iTabDragOver += dir;
    }
    damageEntire();
}

void CHyprBar::renderTabs(Render::CRenderContext& ctx, CBox* barBox, const float scale, const float a) {
    const auto PWINDOW = m_pWindow.lock();
    if (!PWINDOW || !wantsTabbar())
        return;

    std::vector<PHLWINDOWREF> solo;
    if (!PWINDOW->grouping().group())
        solo.push_back(PWINDOW);
    const auto& members = PWINDOW->grouping().group() ? PWINDOW->grouping().group()->windows() : solo;
    const int N = (int)members.size();

    const auto HEIGHT = g_pGlobalState->config.barHeight->value();
    // Highlight the group's current tab, not the globally focused window: the
    // tabbar is drawn by the group's current window, so it must stay highlighted
    // even when another app has focus.
    const auto CURRENT = PWINDOW->grouping().group() ? PWINDOW->grouping().group()->current() : PWINDOW;
    const auto FONT    = g_pGlobalState->config.barTextFont->value();

    // Tabs follow the titlebar palette (the Lua config sets bar_color/col.text
    // from the Omarchy theme), so switching theme recolors the whole chrome.
    const CHyprColor BASE  = configColor(g_pGlobalState->config.barColor->value());
    const CHyprColor TEXT  = configColor(g_pGlobalState->config.textColor->value());
    const CHyprColor ROW   = CHyprColor(BASE.r * 0.60, BASE.g * 0.60, BASE.b * 0.60, BASE.a);
    const CHyprColor TABIN = CHyprColor(BASE.r * 0.78, BASE.g * 0.78, BASE.b * 0.78, BASE.a);
    // Contrast between the current tab and the rest comes from the text color,
    // not the weight: lift the current tab toward white, pull the others toward
    // the tab background so they read dimmer.
    const CHyprColor TXTACT = CHyprColor(TEXT.r + (1.F - TEXT.r) * 0.35F, TEXT.g + (1.F - TEXT.g) * 0.35F, TEXT.b + (1.F - TEXT.b) * 0.35F, 1.F);
    const CHyprColor TXTIN  = CHyprColor(TEXT.r + (BASE.r - TEXT.r) * 0.45F, TEXT.g + (BASE.g - TEXT.g) * 0.45F, TEXT.b + (BASE.b - TEXT.b) * 0.45F, 1.F);
    const CHyprColor CLOSE  = CHyprColor(TXTACT.r, TXTACT.g, TXTACT.b, 0.9F);
    // tab_close_active_only: draw the ✕ only on the current tab, and only while
    // the group has focus. Without it every tab keeps its ✕ as before.
    const bool CLOSEACTIVEONLY = g_pGlobalState->config.tabCloseActiveOnly->value();
    const bool WINDOWFOCUSED   = PWINDOW == Desktop::focusState()->window();

    const double W = assignedBoxGlobal().w;
    if (W < 1)
        return;
    const TabStrip s    = makeTabStrip(PWINDOW, W, HEIGHT, tabHeight(), compactTabs());
    const double   TABW = s.tabW;
    // The title texture is cached per bar (only the current member draws the
    // tabbar), so the key must include the geometry that decides the ellipsis:
    // each window's bar would otherwise keep the truncation of an older N/width
    // and switching tabs changed how short every tab's text looked.
    const int TAB_FONT = (int)std::round(11 * scale);
    const int TAB_MAXW = (int)(TABW * scale) - (int)(28 * scale);
    // Tabs follow the titlebar weight; the same weight for every tab.
    const int TAB_WEIGHT = g_pGlobalState->config.barTextWeight->value().m_value;
    const double glyphY  = tabGlyphMidY(barBox, s.y, s.h, scale);

    if (!s.compact) {
        CBox rowBox = {barBox->x, barBox->y + (int)(s.y * scale), (int)(W * scale), (int)(s.h * scale)};
        g_pHyprOpenGL->renderRect(ctx, rowBox, CHyprColor(ROW.r, ROW.g, ROW.b, ROW.a * a), {});
    }

    // The keys this frame draws. The cache is keyed by title (and the geometry
    // that decides the ellipsis), so a window that retitles itself leaves the
    // texture of every earlier title behind, keyed by text no tab has any more --
    // twelve titles of one grouped window were twelve textures held until a
    // config reload. Collected while the tabs are drawn, and applied only after
    // the loop below: an early return or a skipped member must not be read as
    // "this tab is gone".
    std::vector<std::string> drawnKeys;
    drawnKeys.reserve(N);

    for (int i = 0; i < N; i++) {
        auto m = members[i].lock();
        if (!m)
            continue;

        const bool ISACTIVE = (N <= 1) || (m == CURRENT);
        CBox       tabBox   = {barBox->x + (int)((s.left + i * TABW) * scale), barBox->y + (int)(s.y * scale), (int)(TABW * scale) - 1, (int)(s.h * scale)};
        g_pHyprOpenGL->renderRect(ctx, tabBox, ISACTIVE ? CHyprColor(BASE.r, BASE.g, BASE.b, BASE.a * a) : CHyprColor(TABIN.r, TABIN.g, TABIN.b, TABIN.a * a), {});

        const std::string title = HB::title(m);
        const std::string key   = std::to_string(TAB_MAXW) + ":" + std::to_string(TAB_FONT) + ":" + (ISACTIVE ? "1:" : "0:") + title;
        auto              it    = m_tabTexs.find(key);
        if (it == m_tabTexs.end()) {
            auto tex = g_pHyprRenderer->renderText(title, ISACTIVE ? TXTACT : TXTIN, TAB_FONT, false, FONT, TAB_MAXW, TAB_WEIGHT);
            it       = m_tabTexs.emplace(key, tex).first;
        }
        drawnKeys.push_back(key);
        if (it->second && it->second->m_texID != 0) {
            // Integer device-pixel position: a half-pixel offset makes the
            // GL_LINEAR texture sample between texels and the text looks blurred.
            CBox titleBox = {tabBox.x + (int)(8 * scale), tabBox.y + (int)std::round((tabBox.h - it->second->m_size.y) / 2.0), it->second->m_size.x, it->second->m_size.y};
            g_pHyprOpenGL->renderTexture(ctx, it->second, titleBox, {.a = a});
        }

        if (!CLOSEACTIVEONLY || (WINDOWFOCUSED && ISACTIVE))
            drawTabClose(ctx, tabBox.x + tabBox.w - (TAB_CLOSE_W * scale) / 2.0, glyphY, scale, CHyprColor(CLOSE.r, CLOSE.g, CLOSE.b, CLOSE.a * a));
    }

    CBox plusBox = {barBox->x + (int)(s.plusX * scale), barBox->y + (int)(s.y * scale), (int)(TAB_PLUS_W * scale), (int)(s.h * scale)};
    // Compact: the + sits on the titlebar, so it must not paint a tab-colored
    // chip — the drag handle to its right is the bar color. The two-row tabbar
    // keeps a slot on the darker row.
    if (!s.compact)
        g_pHyprOpenGL->renderRect(ctx, plusBox, CHyprColor(TABIN.r, TABIN.g, TABIN.b, TABIN.a * a), {});
    const CHyprColor plusCol{TEXT.r, TEXT.g, TEXT.b, TEXT.a * a};
    drawTabPlus(ctx, plusBox.x + plusBox.w / 2.0 + TAB_PLUS_NUDGE * scale, glyphY, scale, plusCol);

    // Drop what this frame did not draw. Up to here the tabs on screen have each
    // recorded their key, so anything left in the map is a title the group no
    // longer has -- a closed tab, a tab that left, a window that retitled
    // itself -- and its texture is not going to be drawn again. This runs after
    // the loop and never on the early returns above, so a frame that skipped a
    // tab (a lock that failed, a bar too narrow to draw at all) keeps its
    // textures instead of throwing away the cache on the way past.
    if (drawnKeys.size() != m_tabTexs.size()) {
        std::erase_if(m_tabTexs, [&drawnKeys](const auto& entry) { return std::find(drawnKeys.begin(), drawnKeys.end(), entry.first) == drawnKeys.end(); });
    }

    // How many title textures this bar's cache holds, published so a scenario can
    // see whether the cache is bounded: with the erasure above it is the tabs on
    // screen, so a grouped window whose title keeps changing holds one texture
    // per tab and not one per title it has ever had.
    //
    // Written when the number *or* the title it drew changed, so a still tabbar
    // costs no file write per frame while a retitled one publishes every title it
    // processed. The number alone was a change-only event: a scenario that cleared
    // the file and then retitled a tab to the same number of tabs never saw a
    // write and read "the plugin published nothing", which says nothing about
    // whether the bar drew. The tmp+rename is writeStateFile's, so a reader never sees
    // a half-written number; the last value that *was* written is kept even when
    // the write fails, so a failed write retries on the next frame instead of
    // being remembered as published.
    const size_t      TABTEXS = m_tabTexs.size();
    const std::string LASTKEY = drawnKeys.empty() ? std::string{} : drawnKeys.back();
    if (auto it = g_tabTexCounts.find(this); it == g_tabTexCounts.end() || it->second.count != TABTEXS || it->second.title != LASTKEY) {
        const char* runtime = std::getenv("XDG_RUNTIME_DIR");
        if (writeStateFile(std::format("{}/omarchy-x-mode.tab-textures", runtime && *runtime ? runtime : "/tmp"), std::format("{}\n", TABTEXS)))
            g_tabTexCounts[this] = STabTexPublished{TABTEXS, LASTKEY};
    }
}

void CHyprBar::applyEnabled() {
    // The same expression draw() compares against, tag included: leaving the tag
    // term out made the two never agree, so every frame repositioned the bar and
    // damaged it again.
    m_bLastEnabledState = g_pGlobalState->config.enabled->value() && xModeEnabled() && onXmodeWorkspace(m_pWindow.lock());
    g_pDecorationPositioner->repositionDeco(this);
    damageEntire();
}


// Why a bar drew nothing, said out loud. The decoration can be alive and reserve
// its 28px while its pass element never reaches the frame -- the port moved the
// pass into the frame's own render context, and a `return` in draw() now leaves no
// band and no error anywhere (one full run: a floating workspace with a correct
// height, and no titlebar in the pixels). Written only when the answer changes, so
// a still desktop costs nothing.
static void publishBarState(const std::string& cls, bool draw, const char* why) {
    static std::unordered_map<std::string, std::string> s_last;
    const auto KEY = cls + (draw ? " draw" : std::string(" skip ") + (why ? why : "?"));
    if (!s_last.empty() && s_last.count(cls) && s_last[cls] == KEY)
        return;
    s_last[cls] = KEY;
    const char* runtime = std::getenv("XDG_RUNTIME_DIR");
    std::string text;
    for (const auto& [k, v] : s_last)
        text += k + " " + v + "\n";
    writeStateFile(std::format("{}/omarchy-x-mode.bar-log", runtime && *runtime ? runtime : "/tmp"), text);
}

void CHyprBar::draw(Render::CRenderContext& ctx, PHLMONITOR pMonitor, const float& a, const Render::SWindowRenderPresentation& presentation) {
    const auto ENABLED = g_pGlobalState->config.enabled->value() && xModeEnabled() && onXmodeWorkspace(m_pWindow.lock());
    if (m_bLastEnabledState != ENABLED)
        applyEnabled();

    // Compact mode changes the reserved height (the second row goes away), and
    // the positioner caches extents, so a toggle has to reposition. Plugin
    // config can change without a reload (refresh_options); the window rule
    // path already repositions from updateRules.
    const bool compactNow = compactTabs() && wantsTabbar();
    if (compactNow != m_bLastCompactTabs) {
        m_bLastCompactTabs = compactNow;
        applyEnabled();
    }

    // The tabbar now reserves the same extents for every group member
    // (getPositioningInfo() no longer depends on the current tab), so a tab
    // switch needs no reposition. It does change what we paint (title, which tab
    // is highlighted), and setCurrent() only damages the window box, not the bar
    // above it — so damage the bar when the current member changes.
    const auto PWINDOW   = m_pWindow.lock();
    const auto PCURRENT  = PWINDOW && PWINDOW->grouping().group() ? PWINDOW->grouping().group()->current() : PWINDOW;
    if (m_pLastGroupCurrent.lock() != PCURRENT) {
        m_pLastGroupCurrent = PCURRENT;
        damageEntire();
    }

    if (m_hidden || !validMapped(m_pWindow) || !ENABLED || !groupCurrent()) {
        publishBarState(HB::appID(m_pWindow.lock()), false, m_hidden ? "hidden" : !validMapped(m_pWindow) ? "not-mapped" : !ENABLED ? "disabled" : "not-current");
        return;
    }

    if (!PWINDOW->m_ruleApplicator->decorate().valueOrDefault()) {
        publishBarState(HB::appID(PWINDOW), false, "no-decorate");
        return;
    }

    publishBarState(HB::appID(PWINDOW), true, nullptr);
    auto data = CBarPassElement::SBarData{this, a};
    g_pHyprRenderer->addPassElement(ctx, makeUnique<CBarPassElement>(data));
}

void CHyprBar::renderPass(Render::CRenderContext& ctx, PHLMONITOR pMonitor, const float& a) {
    const auto  PWINDOW = m_pWindow.lock();

    static auto PENABLEBLURGLOBAL = CConfigValue<Config::BOOL>("decoration:blur:enabled");
    const auto  BARCOLOR          = titlebarBarColor(PWINDOW);
    const auto  HEIGHT            = titlebarHeight(PWINDOW);
    const auto  PRECEDENCE        = g_pGlobalState->config.barPrecedenceOverBorder->value();
    const auto  ALIGNBUTTONS      = titlebarButtonsAlign(PWINDOW);
    const auto  ENABLETITLE       = g_pGlobalState->config.barTitleEnabled->value();
    const auto  ENABLEBLUR        = g_pGlobalState->config.barBlur->value();
    const auto  INACTIVECOLOR     = g_pGlobalState->config.inactiveButtonColor->value();

    const auto TABCLOSEACTIVEONLY = g_pGlobalState->config.tabCloseActiveOnly->value();
    const bool COMPACTTABS        = compactTabs() && wantsTabbar();

    if (INACTIVECOLOR > 0 || TABCLOSEACTIVEONLY) {
        bool currentWindowFocus = PWINDOW == Desktop::focusState()->window();
        if (currentWindowFocus != m_bWindowHasFocus) {
            m_bWindowHasFocus = currentWindowFocus;
            m_bButtonsDirty   = true;
            if (TABCLOSEACTIVEONLY)
                damageEntire();
        }
    }

    const CHyprColor DEST_COLOR = m_bForcedBarColor.value_or(BARCOLOR);
    if (DEST_COLOR != m_cRealBarColor->goal())
        *m_cRealBarColor = DEST_COLOR;

    CHyprColor color = m_cRealBarColor->value();

    color.a *= a;
    const bool BUTTONSRIGHT = ALIGNBUTTONS != "left";
    const bool SHOULDBLUR   = ENABLEBLUR && *PENABLEBLURGLOBAL && color.a < 1.F;

    if (HEIGHT < 1) {
        m_iLastHeight = HEIGHT;
        return;
    }

    const auto PWORKSPACE      = PWINDOW->m_workspace;
    const auto WORKSPACEOFFSET = PWORKSPACE && !HB::pinned(PWINDOW) ? PWORKSPACE->m_renderOffset->value() : Vector2D();

    const auto ROUNDING = HB::rounding(PWINDOW) + (PRECEDENCE ? 0 : HB::borderSize(PWINDOW));

    const auto scaledRounding = ROUNDING > 0 ? ROUNDING * pMonitor->m_scale - 2 /* idk why but otherwise it looks bad due to the gaps */ : 0;

    m_seExtents = {{0, HEIGHT}, {}};

    const auto DECOBOX = assignedBoxGlobal();

    const auto BARBUF = DECOBOX.size() * pMonitor->m_scale;

    CBox       titleBarBox = {DECOBOX.x - pMonitor->m_position.x, DECOBOX.y - pMonitor->m_position.y, DECOBOX.w,
                              HEIGHT + ROUNDING * 3 /* to fill the bottom cuz we can't disable rounding there */};

    titleBarBox.translate(HB::floatingOffset(PWINDOW)).scale(pMonitor->m_scale).round();

    if (titleBarBox.w < 1 || titleBarBox.h < 1)
        return;

    // (tim) Fill the window box with the bar color, so an app that paints late
    // (Chromium, LibreOffice) shows the theme background instead of the
    // wallpaper / white while it comes up. This pass element is on the UNDER
    // layer, so it sits behind the window content; drawn before the bar's
    // scissor so it can cover the content area below the bar.
    // The element's bounding box has to cover this fill as well as the bar
    // (CBarPassElement::boundingBox): an element whose declared box misses the
    // frame's damage is discarded, so with the bar's box alone the fill came and
    // went and the band it covers flickered.
    {
        CBox winBox = windowBoxGlobal().translate(-pMonitor->m_position);
        winBox.scale(pMonitor->m_scale).round();
        if (winBox.w >= 1 && winBox.h >= 1)
            g_pHyprOpenGL->renderRect(ctx, winBox, color, {.round = scaledRounding, .roundingPower = HB::roundingPower(PWINDOW)});
    }

    g_pHyprOpenGL->scissor(ctx, titleBarBox);

    if (ROUNDING) {
        // the +1 is a shit garbage temp fix until renderRect supports an alpha matte
        CBox windowBox = {PWINDOW->position(Desktop::View::IGeometric::GEOMETRIC_CURRENT).x + HB::floatingOffset(PWINDOW).x - pMonitor->m_position.x + 1,
                          PWINDOW->position(Desktop::View::IGeometric::GEOMETRIC_CURRENT).y + HB::floatingOffset(PWINDOW).y - pMonitor->m_position.y + 1,
                          PWINDOW->size(Desktop::View::IGeometric::GEOMETRIC_CURRENT).x - 2, PWINDOW->size(Desktop::View::IGeometric::GEOMETRIC_CURRENT).y - 2};

        if (windowBox.w < 1 || windowBox.h < 1)
            return;

        glClearStencil(0);
        glClear(GL_STENCIL_BUFFER_BIT);

        g_pHyprOpenGL->setCapStatus(GL_STENCIL_TEST, true);

        glStencilFunc(GL_ALWAYS, 1, -1);
        glStencilOp(GL_KEEP, GL_KEEP, GL_REPLACE);

        glColorMask(GL_FALSE, GL_FALSE, GL_FALSE, GL_FALSE);

        windowBox.translate(WORKSPACEOFFSET).scale(pMonitor->m_scale).round();
        g_pHyprOpenGL->renderRect(ctx, windowBox, CHyprColor(0, 0, 0, 0), {.round = scaledRounding, .roundingPower = HB::roundingPower(m_pWindow.lock())});
        glColorMask(GL_TRUE, GL_TRUE, GL_TRUE, GL_TRUE);

        glStencilFunc(GL_NOTEQUAL, 1, -1);
        glStencilOp(GL_KEEP, GL_KEEP, GL_REPLACE);
    }

    if (SHOULDBLUR)
        g_pHyprOpenGL->renderRect(ctx, titleBarBox, color, {.round = scaledRounding, .roundingPower = HB::roundingPower(m_pWindow.lock()), .blur = true, .blurA = a});
    else
        g_pHyprOpenGL->renderRect(ctx, titleBarBox, color, {.round = scaledRounding, .roundingPower = HB::roundingPower(m_pWindow.lock())});

    // render title. Compact tabs use the titlebar row, so the centred title
    // would sit on top of them.
    if (ENABLETITLE && !COMPACTTABS && (m_szLastTitle != HB::title(PWINDOW) || m_bWindowSizeChanged || !m_pTextTex || m_pTextTex->m_texID == 0 || m_bTitleColorChanged)) {
        m_szLastTitle = HB::title(PWINDOW);
        renderBarTitle(ctx, BARBUF, pMonitor->m_scale);
    }

    if (ROUNDING) {
        // cleanup stencil
        glClearStencil(0);
        glClear(GL_STENCIL_BUFFER_BIT);
        g_pHyprOpenGL->setCapStatus(GL_STENCIL_TEST, false);
        glStencilMask(-1);
        glStencilFunc(GL_ALWAYS, 1, 0xFF);
    }

    CBox textBox = {titleBarBox.x, titleBarBox.y, (int)BARBUF.x, (int)(HEIGHT * pMonitor->m_scale)};
    if (ENABLETITLE && !COMPACTTABS && m_pTextTex) {
        const auto BARPADDING       = titlebarPadding(PWINDOW);
        const auto BARBUTTONPADDING = titlebarButtonPadding(PWINDOW);
        const auto ALIGN            = titlebarTextAlign(PWINDOW);

        float      buttonSizes = BARBUTTONPADDING;
        for (auto& b : titlebarButtons(PWINDOW)) {
            buttonSizes += b.size + BARBUTTONPADDING;
        }

        const auto scaledBorderSize  = HB::borderSize(PWINDOW) * pMonitor->m_scale;
        const auto scaledButtonsSize = buttonSizes * pMonitor->m_scale;
        const auto scaledBarPadding  = BARPADDING * pMonitor->m_scale;
        const auto xOffset           = ALIGN == "left" ? std::round(scaledBarPadding + (BUTTONSRIGHT ? 0 : scaledButtonsSize)) :
                                                         std::round(((BARBUF.x - scaledBorderSize) / 2.0 - m_pTextTex->m_size.x / 2.0));
        const auto yOffset           = std::round((HEIGHT * pMonitor->m_scale - m_pTextTex->m_size.y) / 2.0);
        CBox       titleBox          = {textBox.x + xOffset, textBox.y + yOffset, m_pTextTex->m_size.x, m_pTextTex->m_size.y};

        g_pHyprOpenGL->renderTexture(ctx, m_pTextTex, titleBox, {.a = a});
    }

    // Tabs first so the close button stays on top of a compact strip.
    renderTabs(ctx, &textBox, pMonitor->m_scale, a);

    renderBarButtons(ctx, &textBox, pMonitor->m_scale, a);
    m_bButtonsDirty = false;

    g_pHyprOpenGL->scissor(ctx, nullptr);

    renderBarButtonsText(ctx, &textBox, pMonitor->m_scale, a);

    m_bWindowSizeChanged = false;
    m_bTitleColorChanged = false;

    // dynamic updates change the extents
    if (m_iLastHeight != HEIGHT) {
        PWINDOW->layoutTarget()->recalc();
        m_iLastHeight = HEIGHT;
    }
}

eDecorationType CHyprBar::getDecorationType() {
    return DECORATION_CUSTOM;
}

void CHyprBar::updateWindow(PHLWINDOW pWindow) {
    damageEntire();

    // Every move and resize ends in updateWindowDecos, which calls this.
    // Hyprland has no geometry event, so this is the one place a window that
    // grew (a client sizing itself, a resize around the centre, a tabbar
    // appearing) can be pulled back below the bar without a timer.
    if (!pWindow)
        return;
    Snap::clampToWorkArea(pWindow);
}

void CHyprBar::onConfigReloaded() {
    m_bButtonsDirty      = true;
    m_bTitleColorChanged = true;
    m_pTextTex           = nullptr;
    m_tabTexs.clear();
    // The cache is empty again, so the count this bar last published no longer
    // describes it: forget it, and the next frame writes the new number out.
    g_tabTexCounts.erase(this);

    g_pDecorationPositioner->repositionDeco(this);
    damageEntire();
}

void CHyprBar::damageEntire() {
    g_pHyprRenderer->damageBox(assignedBoxGlobal());
}

Vector2D CHyprBar::cursorRelativeToBar() {
    return g_pInputManager->getMouseCoordsInternal() - assignedBoxGlobal().pos();
}

eDecorationLayer CHyprBar::getDecorationLayer() {
    return DECORATION_LAYER_UNDER;
}

uint64_t CHyprBar::getDecorationFlags() {
    return DECORATION_ALLOWS_MOUSE_INPUT | (g_pGlobalState->config.barPartOfWindow->value() ? DECORATION_PART_OF_MAIN_WINDOW : 0);
}

CBox CHyprBar::assignedBoxGlobal() {
    if (!validMapped(m_pWindow))
        return {};

    CBox box = m_bAssignedBox;
    box.translate(g_pDecorationPositioner->getEdgeDefinedPoint(DECORATION_EDGE_TOP, m_pWindow.lock()));

    const auto PWORKSPACE      = m_pWindow->m_workspace;
    const auto WORKSPACEOFFSET = PWORKSPACE && !HB::pinned(m_pWindow.lock()) ? PWORKSPACE->m_renderOffset->value() : Vector2D();

    return box.translate(WORKSPACEOFFSET);
}

CBox CHyprBar::windowBoxGlobal() {
    if (!validMapped(m_pWindow))
        return {};

    const auto PWINDOW         = m_pWindow.lock();
    const auto PWORKSPACE      = PWINDOW->m_workspace;
    const auto WORKSPACEOFFSET = PWORKSPACE && !HB::pinned(PWINDOW) ? PWORKSPACE->m_renderOffset->value() : Vector2D();

    // The box the renderer gives the surfaces (renderWindow: position + workspace
    // slide + floating offset), so the fill and the bar land where the window is
    // -- including mid-slide, which the fill used to ignore.
    return CBox{PWINDOW->position(Desktop::View::IGeometric::GEOMETRIC_CURRENT) + WORKSPACEOFFSET + HB::floatingOffset(PWINDOW),
                PWINDOW->size(Desktop::View::IGeometric::GEOMETRIC_CURRENT)};
}

PHLWINDOW CHyprBar::getOwner() {
    return m_pWindow.lock();
}

void CHyprBar::updateRules() {
    const auto PWINDOW              = m_pWindow.lock();
    auto       prevHidden           = m_hidden;
    auto       prevForcedTitleColor = m_bForcedTitleColor;

    m_bForcedBarColor   = std::nullopt;
    m_bForcedTitleColor = std::nullopt;
    m_hidden            = false;

    if (PWINDOW->m_ruleApplicator->m_otherProps.props.contains(g_pGlobalState->nobarRuleIdx))
        m_hidden = truthy(PWINDOW->m_ruleApplicator->m_otherProps.props.at(g_pGlobalState->nobarRuleIdx)->effect);
    if (PWINDOW->m_ruleApplicator->m_otherProps.props.contains(g_pGlobalState->barColorRuleIdx))
        m_bForcedBarColor = CHyprColor(Config::ParserUtils::parseColor(PWINDOW->m_ruleApplicator->m_otherProps.props.at(g_pGlobalState->barColorRuleIdx)->effect).value_or(0));
    if (PWINDOW->m_ruleApplicator->m_otherProps.props.contains(g_pGlobalState->titleColorRuleIdx))
        m_bForcedTitleColor = CHyprColor(Config::ParserUtils::parseColor(PWINDOW->m_ruleApplicator->m_otherProps.props.at(g_pGlobalState->titleColorRuleIdx)->effect).value_or(0));

    g_pDecorationPositioner->repositionDeco(this);
    if (prevForcedTitleColor != m_bForcedTitleColor)
        m_bTitleColorChanged = true;

    // Hiding or showing the bar does not move the window, and the positioner
    // does not call back into updateWindow, so the fit has to run from here.
    // A window clamped while the bar was still reported gets its gap back once
    // the no_bar rule has actually hidden it.
    if (PWINDOW)
        Snap::clampToWorkArea(PWINDOW);
}

void CHyprBar::damageOnButtonHover() {
    const auto PWINDOW          = m_pWindow.lock();
    const auto BARPADDING       = titlebarPadding(PWINDOW);
    const auto BARBUTTONPADDING = titlebarButtonPadding(PWINDOW);
    const auto HEIGHT           = titlebarHeight(PWINDOW);
    const auto ALIGNBUTTONS     = titlebarButtonsAlign(PWINDOW);
    const bool BUTTONSRIGHT     = ALIGNBUTTONS != "left";

    float      offset = BARPADDING;

    const auto COORDS = cursorRelativeToBar();

    for (auto& b : titlebarButtons(PWINDOW)) {
        const auto BARBUF     = Vector2D{(int)assignedBoxGlobal().w, HEIGHT};
        Vector2D   currentPos = Vector2D{(BUTTONSRIGHT ? BARBUF.x - BARBUTTONPADDING - b.size - offset : offset), (BARBUF.y - b.size) / 2.0}.floor();

        bool       hover = VECINRECT(COORDS, currentPos.x, currentPos.y, currentPos.x + b.size + BARBUTTONPADDING, currentPos.y + b.size);

        if (hover != m_bButtonHovered) {
            m_bButtonHovered = hover;
            damageEntire();
        }

        offset += BARBUTTONPADDING + b.size;
    }
}
