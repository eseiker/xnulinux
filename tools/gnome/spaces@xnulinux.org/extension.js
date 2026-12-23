// SPDX-License-Identifier: GPL-2.0-only
// The workspaces and the hosted macOS's desktops (Spaces) as one row: while the hosted macOS is full screen on this
// workspace (tools/hosted/xnu-view.py), a swipe between workspaces moves between its desktops, and only from the first
// of them backwards, or from the last one onwards, between workspaces.
//
// The Shell's own swipe tracker stays the one that follows the fingers, and decides at the end where a swipe goes: its
// three signals go to the Shell's workspace animation as before, or to the window, which passes them to macOS
// (org.xnulinux.View.Spaces on the session bus). Without a macOS that says its desktops, every swipe is the Shell's.
import Gio from 'gi://Gio';
import GObject from 'gi://GObject';

import * as Main from 'resource:///org/gnome/shell/ui/main.js';
import {Extension} from 'resource:///org/gnome/shell/extensions/extension.js';

const VIEW = 'org.xnulinux.view';	// the window's application ID, and its name on the bus

const Spaces = Gio.DBusProxy.makeProxyWrapper(`<node>
  <interface name="org.xnulinux.View.Spaces">
    <property name="Index" type="i" access="read"/>
    <property name="Count" type="i" access="read"/>
    <method name="Begin"/>
    <method name="Move"><arg type="d" direction="in"/></method>
    <method name="End"><arg type="i" direction="in"/><arg type="d" direction="in"/></method>
  </interface>
</node>`);

export default class XnulinuxSpaces extends Extension {
    enable() {
        // the window may come later, and go: the proxy follows the name, and does not start it
        this._spaces = new Spaces(Gio.DBus.session, VIEW, '/org/xnulinux/view',
            (proxy, error) => error && logError(error, 'xnulinux Spaces'),
            null, Gio.DBusProxyFlags.DO_NOT_AUTO_START);
        this._shell = Main.wm._workspaceAnimation;
        this._tracker = this._shell._swipeTracker;
        this._route = null;	// whose the swipe under way is: 'shell', 'macos', or 'open' until it has a direction
        this._handlers = [
            ['begin', this._begin], ['update', this._update], ['end', this._end],
        ].map(([signal, handler]) => {
            GObject.signal_handlers_block_matched(this._tracker, {signalId: signal});
            return this._tracker.connect(signal, handler.bind(this));
        });
    }

    disable() {
        if (this._route === 'macos')
            this._spaces.EndRemote(0, 0, () => {});
        this._handlers.forEach(id => this._tracker.disconnect(id));
        for (const signal of ['begin', 'update', 'end'])
            GObject.signal_handlers_unblock_matched(this._tracker, {signalId: signal});
        this._spaces = this._shell = this._tracker = this._route = this._handlers = null;
    }

    _macosHere() {
        const window = global.display.focus_window;
        return window?.get_wm_class() === VIEW && window.is_fullscreen() &&
            this._spaces.g_name_owner !== null && this._spaces.Count > 0;
    }

    _begin(tracker, monitor) {
        // an animation of the Shell's own that is still going is the Shell's to take up again
        if (this._shell.gestureActive || !this._macosHere()) {
            this._route = 'shell';
            this._shell._switchWorkspaceBegin(tracker, monitor);
            return;
        }
        this._route = 'open';
        this._monitor = monitor;
        this._progress = 0;
        // one desktop back, this one, the next one
        tracker.confirmSwipe(global.display.get_monitor_geometry(monitor).width, [-1, 0, 1], 0, 0);
    }

    _update(tracker, progress) {
        if (this._route === 'open' && progress !== 0) {
            const {Index: index, Count: count} = this._spaces;
            if (progress < 0 ? index > 0 : index < count - 1) {
                this._route = 'macos';
                this._first = -index;
                this._spaces.BeginRemote(() => {});
            } else {
                // out of macOS: the Shell's swipe from here on, from where its workspaces are
                this._route = 'shell';
                this._shell._switchWorkspaceBegin(tracker, this._monitor);
                return;
            }
        }
        if (this._route === 'shell') {
            this._shell._switchWorkspaceUpdate(tracker, progress);
        } else if (this._route === 'macos') {
            this._progress = progress;
            this._spaces.MoveRemote(progress, () => {});
        }
    }

    _end(tracker, duration, target) {
        const route = this._route;
        this._route = null;
        if (route === 'shell') {
            this._shell._switchWorkspaceEnd(tracker, duration, target);
        } else if (route === 'macos') {
            // desktops a second at which the Shell would set out for the target: an ease-out cubic's first slope
            const speed = duration > 0 ? 3000 * (target - this._progress) / duration : 0;
            this._spaces.EndRemote(target, speed, () => {});
        }
    }
}
