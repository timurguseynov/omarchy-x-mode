#pragma once
// One place for what Hyprland 0.57 moved.
//
// 0.57 broke the window object apart: the title and the app id live in
// `metadata()`, the group is a membership object behind `grouping()`, the pinned
// flag is a bit in `m_state`, and a workspace's id is a variant of "numbered" and
// "special". The pack touches those from the tabbar, the snap engine, the drag
// session and the state writes, so the translation lives here once instead of at
// every call site -- the next such move upstream costs one file, not fifty.

#include <hyprland/src/desktop/view/window/Window.hpp>
#include <hyprland/src/desktop/view/window/WindowMetadata.hpp>
#include <hyprland/src/desktop/view/window/WindowPresentation.hpp>
#include <hyprland/src/desktop/view/window/WindowBackend.hpp>
#include <hyprland/src/desktop/view/window/WindowFullscreenPolicy.hpp>
#include <hyprland/src/desktop/view/window/WindowGroupMembership.hpp>
#include <hyprland/src/workspace/HLWorkspace.hpp>

namespace HB {
    inline SP<Desktop::View::CGroup> groupOf(PHLWINDOW w) {
        return w ? w->grouping().group() : nullptr;
    }

    inline bool pinned(PHLWINDOW w) {
        return w && (w->m_state & Desktop::View::WINDOW_STATE_PINNED);
    }

    inline bool mapped(PHLWINDOW w) {
        return w && w->mapped();
    }

    // The fullscreen policy is its own object in 0.57; the flag lives there, and
    // it has a setter of its own.
    inline bool allowedOverFullscreen(PHLWINDOW w) {
        return w && w->fullscreenPolicy().allowedOverFullscreen();
    }

    inline void setAllowedOverFullscreen(PHLWINDOW w, bool on) {
        if (w)
            w->fullscreenPolicy().setAllowedOverFullscreen(on);
    }

    // X11 override-redirect and modal are backend traits in 0.57.
    inline bool overrideRedirect(PHLWINDOW w) {
        return w && w->backend().traits().overrideRedirect;
    }

    inline bool modal(PHLWINDOW w) {
        return w && w->backend().traits().modal;
    }

    inline bool suggestsFloat(PHLWINDOW w) {
        return w && w->suggestsFloat();
    }

    inline PHLWINDOW parentOf(PHLWINDOW w) {
        return w ? w->backend().parent() : nullptr;
    }

    inline const std::string& title(PHLWINDOW w) {
        static const std::string EMPTY;
        return w ? w->metadata().title() : EMPTY;
    }

    inline const std::string& appID(PHLWINDOW w) {
        static const std::string EMPTY;
        return w ? w->metadata().appID() : EMPTY;
    }

    inline const std::string& initialAppID(PHLWINDOW w) {
        static const std::string EMPTY;
        return w ? w->metadata().initialAppID() : EMPTY;
    }

    // Rounding, the border's real size and the floating offset moved onto the
    // window's presentation object, which is where the renderer reads them.
    inline float rounding(PHLWINDOW w) {
        return w ? w->presentation().rounding() : 0.F;
    }

    inline float roundingPower(PHLWINDOW w) {
        return w ? w->presentation().roundingPower() : 2.F;
    }

    inline int borderSize(PHLWINDOW w) {
        return w ? w->presentation().borderSize() : 0;
    }

    inline Vector2D floatingOffset(PHLWINDOW w) {
        return w ? w->presentation().floatingOffset() : Vector2D{};
    }

    inline std::span<const SP<IHyprWindowDecoration>> decorations(PHLWINDOW w) {
        static const std::span<const SP<IHyprWindowDecoration>> EMPTY;
        return w ? w->presentation().decorations() : EMPTY;
    }

    // The numbered id of a workspace, or -1 for a special/named one: the pack's
    // rules are written for the numbered spaces it deals windows on.
    inline int64_t workspaceId(PHLWORKSPACE ws) {
        if (!ws)
            return -1;
        const auto ID = ws->id();
        if (const auto* NUM = std::get_if<Workspace::SWorkspaceNumberedID>(&ID))
            return sc<int64_t>(NUM->value);
        return -1;
    }
}
