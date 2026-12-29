package dev.tandem.phone;

import android.net.Uri;
import android.telecom.*;

/**
 * Follows and controls SIM calls: mute, speaker, keypad, answer, end. Android binds this during calls only when the
 * MANAGE_ONGOING_CALLS app-op is allowed (install.sh does that); without it TandemService falls back to basic call state.
 */
@SuppressWarnings("deprecation")
public class CallControl extends InCallService {
    static volatile CallControl self;
    private static volatile long speakerUntil;
    /**
     * When a call is dialled or answered from the Mac over Bluetooth, nobody is holding the phone to their ear. Runs out by
     * itself: if that call never starts, the next one, perhaps made on the phone hours later, must not be out loud.
     */
    static void wantSpeaker(boolean on) { speakerUntil = on ? android.os.SystemClock.elapsedRealtime() + 20_000 : 0; }

    private final Call.Callback cb = new Call.Callback() {
        @Override public void onStateChanged(Call c, int s) { push(); }
        @Override public void onDetailsChanged(Call c, Call.Details d) { push(); }
    };

    @Override public void onCallAdded(Call c) { self = this; c.registerCallback(cb); holdMic(); push(); }
    @Override public void onCallRemoved(Call c) { c.unregisterCallback(cb); push(); }
    @Override public void onCallAudioStateChanged(CallAudioState s) { holdMic(); push(); }
    @Override public boolean onUnbind(android.content.Intent i) {
        self = null; wantSpeaker(false);
        TandemService t = TandemService.self;
        if (t != null) t.callUpdate("idle", "", "", false, false, false);
        return super.onUnbind(i);
    }

    /** The call the controls act on: one that is ringing, else the one in progress. */
    private Call current() {
        Call best = null;
        for (Call c : getCalls()) {
            int s = c.getState();
            if (s == Call.STATE_RINGING) return c;
            if (s == Call.STATE_DISCONNECTED || s == Call.STATE_DISCONNECTING) continue;
            if (best == null || best.getState() == Call.STATE_HOLDING) best = c;
        }
        return best;
    }

    /**
     * Main thread. Only one mic is ever in the call: while the Mac has it, this phone's stays off, even if Android turns
     * it back on (it does when another call is answered) or someone taps Mute on the phone.
     */
    void holdMic() {
        TandemService t = TandemService.self;
        CallAudioState a = getCallAudioState();
        if (t != null && t.onMac() && (a == null || !a.isMuted())) setMuted(true);
    }

    /** Main thread. Hands the call to the Mac, or back to the phone. */
    void quiet(boolean on) {
        wantSpeaker(false);
        setMuted(on);
        CallAudioState a = getCallAudioState();
        if (on && a != null && a.getRoute() == CallAudioState.ROUTE_SPEAKER) setAudioRoute(CallAudioState.ROUTE_WIRED_OR_EARPIECE);
    }

    private void push() {
        TandemService t = TandemService.self;
        if (t == null) return;
        Call c = current();
        if (c == null) { t.callUpdate("idle", "", "", false, false, true); return; }
        int s = c.getState();
        CallAudioState a = getCallAudioState();
        int route = a == null ? 0 : a.getRoute();
        if (speakerUntil > android.os.SystemClock.elapsedRealtime() && a != null && (s == Call.STATE_DIALING || s == Call.STATE_ACTIVE)) {
            wantSpeaker(false);
            if (route == CallAudioState.ROUTE_EARPIECE) setAudioRoute(CallAudioState.ROUTE_SPEAKER); // leave headsets alone
        }
        Uri h = c.getDetails().getHandle();
        String number = h == null ? "" : h.getSchemeSpecificPart(), name = c.getDetails().getContactDisplayName();
        String state = s == Call.STATE_RINGING ? "ringing" : s == Call.STATE_ACTIVE || s == Call.STATE_HOLDING ? "offhook" : "dialing";
        t.callUpdate(state, number, name, a != null && a.isMuted(), route == CallAudioState.ROUTE_SPEAKER, true);
    }

    /** Main thread. Returns false if there is no call to act on. */
    boolean command(String what, boolean on, String digit) {
        Call c = current();
        if (c == null) return false;
        switch (what) {
            case "answer": c.answer(VideoProfile.STATE_AUDIO_ONLY); return true;
            case "hangup": if (c.getState() == Call.STATE_RINGING) c.reject(Call.REJECT_REASON_DECLINED); else c.disconnect(); return true;
            case "mute": setMuted(on); return true;
            case "speaker": setAudioRoute(on ? CallAudioState.ROUTE_SPEAKER : CallAudioState.ROUTE_WIRED_OR_EARPIECE); return true;
            case "tone":
                if (digit.length() == 1 && "0123456789*#".contains(digit)) {
                    c.playDtmfTone(digit.charAt(0));
                    getMainThreadHandler().postDelayed(c::stopDtmfTone, 200);
                }
                return true;
        }
        return false;
    }
    private android.os.Handler getMainThreadHandler() { return new android.os.Handler(android.os.Looper.getMainLooper()); }
}
