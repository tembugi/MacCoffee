import Foundation

/// Stay Online's decisions, with the Wi-Fi and the clock simulated.
func stayOnlineTests() {
    typealias Policy = StayOnlinePolicy
    let start = Date(timeIntervalSinceReferenceDate: 0)
    func at(_ seconds: TimeInterval) -> Date { start + seconds }
    let home = Policy.WiFi(signal: -55)
    let fading = Policy.WiFi(signal: -84)
    let offline = Policy.WiFi(linked: false, signal: 0)
    let hotspot = Policy.WiFi(onHotspot: true, signal: -50)

    var p = Policy()
    check("Stay Online: on good home Wi-Fi it does nothing", p.decide(home, now: at(0)) == .wait && p.nextCheck == nil)
    check("Stay Online: with Wi-Fi off it does nothing",
          p.decide(Policy.WiFi(powerOn: false, linked: false, signal: 0), now: at(0)) == .wait && p.nextCheck == nil)
    check("Stay Online: on a cable it does nothing",
          p.decide(Policy.WiFi(linked: false, signal: 0, otherConnection: true), now: at(60)) == .wait && p.nextCheck == nil)

    // Leaving home: the Wi-Fi drops.
    p = Policy()
    check("Wi-Fi drops: macOS gets a moment to rejoin", p.decide(offline, now: at(0)) == .wait && p.nextCheck == at(3))
    check("Wi-Fi drops: then it looks for home", p.decide(offline, now: at(3)) == .checkHome)
    check("Wi-Fi drops, home out of reach: joins the hotspot", p.homeChecked(signal: nil, wifi: offline, now: at(5)) == .joinHotspot)

    p = Policy()
    _ = p.decide(offline, now: at(0))
    check("Wi-Fi drops, home weak: joins the hotspot", p.homeChecked(signal: -78, wifi: offline, now: at(5)) == .joinHotspot)

    p = Policy()
    _ = p.decide(offline, now: at(0))
    check("Wi-Fi drops, home still good: joins home", p.homeChecked(signal: -60, wifi: offline, now: at(5)) == .joinHome)

    p = Policy()
    _ = p.decide(Policy.WiFi(signal: -77), now: at(0))
    check("Wi-Fi drops after fading: macOS gets a moment to rejoin", p.decide(offline, now: at(1)) == .wait && p.nextCheck == at(4))
    check("Wi-Fi drops after fading: joins the hotspot without looking for home", p.decide(offline, now: at(4)) == .joinHotspot)
    check("hotspot join fails: then it looks for home", { p.joinFailed(home: false, at: at(20)); return p.decide(offline, now: at(20)) == .checkHome }())

    // Leaving home: the signal fades before it drops.
    p = Policy()
    check("signal fading: waits to be sure", p.decide(fading, now: at(0)) == .wait && p.nextCheck == at(10))
    check("signal fading for 9 s: still waits", p.decide(fading, now: at(9)) == .wait)
    check("signal fading for 10 s: joins the hotspot", p.decide(fading, now: at(10)) == .joinHotspot)

    p = Policy()
    _ = p.decide(fading, now: at(0))
    _ = p.decide(home, now: at(5))
    check("signal recovers: the wait starts over", p.decide(fading, now: at(12)) == .wait && p.nextCheck == at(22))

    // Coming home: on the hotspot.
    p = Policy()
    check("on the hotspot: looks for home", p.decide(hotspot, now: at(0)) == .checkHome)
    check("home not there: looks again in 30 s",
          p.homeChecked(signal: nil, wifi: hotspot, now: at(2)) == .wait && p.nextCheck == at(32))
    check("before then: waits", p.decide(hotspot, now: at(20)) == .wait && p.nextCheck == at(32))
    check("30 s later: looks again", p.decide(hotspot, now: at(32)) == .checkHome)
    check("home good once: makes sure 10 s later",
          p.homeChecked(signal: -65, wifi: hotspot, now: at(34)) == .wait && p.nextCheck == at(44))
    check("home good twice: joins home", p.homeChecked(signal: -64, wifi: hotspot, now: at(44)) == .joinHome)

    p = Policy()
    _ = p.homeChecked(signal: -65, wifi: hotspot, now: at(0))
    check("home good, then weak: stays on the hotspot",
          p.homeChecked(signal: -76, wifi: hotspot, now: at(10)) == .wait && p.nextCheck == at(40))
    check("home weak at the edge of reach: stays on the hotspot",
          p.homeChecked(signal: -75, wifi: hotspot, now: at(40)) == .wait)

    // Failures.
    p = Policy()
    p.joinFailed(home: true, at: at(0))
    _ = p.homeChecked(signal: -60, wifi: hotspot, now: at(10))
    check("home failed to join: not retried for a while", p.homeChecked(signal: -60, wifi: hotspot, now: at(20)) == .wait)
    check("home failed to join: retried after 5 minutes", p.homeChecked(signal: -60, wifi: hotspot, now: at(300)) == .joinHome)

    p = Policy()
    _ = p.decide(offline, now: at(0))
    p.joinFailed(home: false, at: at(10))
    check("offline, hotspot just failed, home weak: joins home anyway",
          p.homeChecked(signal: -78, wifi: offline, now: at(12)) == .joinHome)
    check("offline, hotspot just failed, no home: tries again in 20 s",
          p.homeChecked(signal: nil, wifi: offline, now: at(14)) == .wait && p.nextCheck == at(30))
    check("offline 20 s later: looks for home again", p.decide(offline, now: at(30)) == .checkHome)
    check("offline, home still out of reach: tries the hotspot again", p.homeChecked(signal: nil, wifi: offline, now: at(32)) == .joinHotspot)

    p = Policy()
    p.joinFailed(home: false, at: at(0))
    _ = p.decide(fading, now: at(1))
    check("signal fading, hotspot just failed: waits before trying again",
          p.decide(fading, now: at(11)) == .wait && p.nextCheck == at(20))

    // Waking up.
    p = Policy()
    p.wokeUp(at: at(0))
    check("just woke up: macOS gets 10 s to rejoin", p.decide(offline, now: at(1)) == .wait && p.nextCheck == at(10))
    check("10 s after waking: back to normal", p.decide(offline, now: at(10)) == .wait && p.nextCheck == at(13))
}
