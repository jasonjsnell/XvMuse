//
//  XvMusePPG.swift
//  XvMuse
//
//  Created by Jason Snell on 7/25/20.
//  Copyright © 2020 Jason Snell. All rights reserved.
//

import Foundation
import XvSensors

//created when a heartbeat is detected
internal struct MusePPGHeartEvent {
    
    init(
        bpm:Double = 0.0,
        pulseStrength:Double = 0.0,
        sdnn:Double = 0.0,
        hrvBaseline:Double = 50.0,
        rmssdMs:Double = 0.0,
        hrvIndex:Double = 0.0
    ) {
        self.bpm = bpm
        self.pulseStrength = pulseStrength
        self.sdnn = sdnn
        self.hrvBaseline = hrvBaseline
        self.rmssdMs = rmssdMs
        self.hrvIndex = hrvIndex
    }
    var bpm:Double
    var pulseStrength:Double
    var sdnn:Double
    var hrvBaseline:Double //0-100 HR-corrected HRV, 50 = on the wearer's master curve
    var rmssdMs:Double     //raw beat-to-beat variability in ms, uncorrected for heart rate
    var hrvIndex:Double    //0-100 scaling of raw RMSSD, uncorrected
}

//continuous data stream of bloodflow and respiratory data
internal struct MuseRespDiagnostic {
    internal var raw: Double
    internal var lp1: Double
    internal var lp2: Double
    internal var bandPassed: Double
    internal var depth: Double
    internal var normalized: Double
    internal var output: Double
}

internal struct MusePPGStreams {
    internal var bloodFlow: [Double]
    internal var resp: [Double]
    internal var respDiagnostic: MuseRespDiagnostic?
    // The detection channel's new samples this packet, each carrying a regular 64 Hz
    // sample-clock time (NOT the jittery BLE packet-arrival time). Empty for non-detection
    // channels. Beat detection runs per-sample over these so beat timing is on a clean grid.
    internal var newSamples: [(t: Double, x: Double)]
    ///Breaths per minute over the trailing minute, nil until trustworthy.
    internal var respRateBpm: Double?
    ///0-1 confidence in respRateBpm.
    internal var respQuality: Double

    init(
        bloodFlow: [Double],
        resp: [Double],
        respDiagnostic: MuseRespDiagnostic? = nil,
        newSamples: [(t: Double, x: Double)] = [],
        respRateBpm: Double? = nil,
        respQuality: Double = 0
    ) {
        self.bloodFlow = bloodFlow
        self.resp = resp
        self.respDiagnostic = respDiagnostic
        self.newSamples = newSamples
        self.respRateBpm = respRateBpm
        self.respQuality = respQuality
    }
}

//packet with both heart beats and stream data combined
internal struct MusePPGResult {
    var heartEvent:MusePPGHeartEvent?
    var streams:MusePPGStreams?
    init(heartEvent: MusePPGHeartEvent? = nil, streams: MusePPGStreams? = nil) {
        self.heartEvent = heartEvent
        self.streams = streams
    }
}

internal class MusePPG {
    
    init() {}
    
    internal func set(deviceName:XvDeviceName) {
        sensor.set(deviceName: deviceName)
        resetDetectionState()
        _ppgAnalyzer.resetMetrics()
        //the HRV engine starts again too, at this headset's true sample rate (27 Dec 2026).
        //The Athena's PPG measured 64.27 Hz against the phone's clock, not 64.
        //The second number is the engine's ripple guard threshold (28 Dec 2026; before, the
        //low-pass corner, 8 Hz and 5 Hz, which is now 5 Hz for every headset): 0.1 on the
        //Athena, 0.2 on the older headsets, whose sensor is noisier (PPGHRVEngine, ROOM LIGHT).
        //This runs on the main thread and the engine on the processing queue, so the restart is
        //left as a note that the processing queue picks up before its next use of the engine.
        //XvMuse calls this when a headset is chosen and when an Athena or a Muse 2 connects or
        //reconnects. An older Muse S that reconnects by itself does not come through here: its
        //engine carries on, with its clock moved on by the time away (feedHRVEngine, rule 3).
        let isAthena = deviceName == .museAthena
        _hrvLock.lock()
        _hrvPendingReset = (isAthena ? 64.27 : 64.0, isAthena ? 0.1 : 0.2)
        _hrvLock.unlock()
    }

    //MARK: HRV engine (27 Dec 2026)

    /* The HRV number comes from its own engine, fed the raw optical samples (see PPGHRVEngine
     in PPGAnalyzer.swift for why). It runs on every sample, also while the forehead gate blocks
     the heart metrics: it judges each beat itself. Its reading does not ride on the heart
     events, which stop while the gate is shut: XvMuse asks for it after every PPG packet
     (takeNewHRVReading) and sends each new one to the delegate on its own.
     Everything below runs on the processing queue, except the note left by set(deviceName:). */
    private let _hrvEngine = PPGHRVEngine()
    private let _hrvLock = NSLock()
    private var _hrvPendingReset: (rate: Double, rippleLimit: Double)?
    private var _hrvSampleRate: Double = 64.0
    private var _hrvDeliveredUpdate: Int = 0

    /* THE ENGINE'S CLOCK AGAINST REAL TIME. The engine counts time in samples, so samples
     that never reach it would make time stand still for it: a reading from before a ten
     minute hole would still count as fresh. Three things keep its clock true and keep it
     from timing a beat across a hole:

     1. Packets that XvMuse throws away in a delivery burst are counted, and the engine is
        told of a hole of exactly that many samples (noteDiscarded).
     2. A SILENCE: when a packet arrives 0.3 s or more after the one before, samples may be
        missing at this point, so the engine starts its wave again (noteGap with no samples).
        If they then arrive late after all, that cost 3 s without a beat and nothing else.
     3. SAMPLES THAT NEVER COME are found by counting. From the first packet on, the samples
        that should have arrived by now (time passed x sample rate) are compared with those
        taken. Late delivery makes the difference rise and fall back; a loss makes it stay.
        So when the samples taken are more than half a second behind, the difference is
        watched: once it has held still for one second, that many samples are taken as
        lost, and the engine's clock is moved on by them. A link too jittery to hold still
        cannot stop the readings: after 10 s in which the difference reached no new low
        and the stream did not stop for a second, it is settled at the lowest it has been
        in the whole watch (the peaks of jitter are lateness, the floor is the loss).
        While late samples keep coming in, a new low keeps coming too, and the watch is
        left alone however long that takes.
        While it is watched no reading is handed on (takeNewHRVReading): the engine's
        clock may be minutes behind, and its reading would be the one from before the
        hole, marked ready. And the engine looks for no beat: where in these samples the
        hole sits is not known until the count settles (a headset could send what it kept
        from before the hole first), so the wave is started again with every packet.
        A smaller difference is taken up slowly (20 s): Bluetooth jitter, and the headset's
        rate against the phone's clock. Samples ahead of the count are taken up at once: a
        sample cannot arrive before it is made, so the count was started late.

     Numbers, from 24 recorded sessions: ordinary jitter put the samples 0.1 to 0.3 s behind
     at worst; silences of 0.3 s or more came about four times an hour; two sessions truly
     lost samples (once 14 s and 19 s in one session).

     What is NOT seen: a loss with no silence of 0.3 s around it (a single lost notification
     of a few samples). The interval across it reads short by the loss; the engine's artefact
     rule catches it only when that is outside the wearer's own variability. A loss between
     0.3 and 0.5 s restarts the wave but does not move the clock, which is then that much
     behind; harmless.
     What is read WRONGLY: late samples that stand still. If more than half a second of
     samples is held back for a full second without coming in (or comes in slower than
     about 1.1 times live speed), it is taken as lost. When it then arrives, the engine's
     clock is ahead by that much for good (it cannot go back), and the wave was started
     again for nothing. Cost: a few seconds without a beat, and the 120 s window is that
     much shorter in real time. Not seen in the 24 sessions, where late samples always
     came in a burst.

     The time used is packetArrivalUptime: when the notification arrived, on a clock that
     cannot be set and keeps counting through sleep. XvMuse sets it before each PPG packet.
     Not the packet's own timestamp, which is the phone's wall clock: setting that during a
     session would read as a hole, or hide one. */
    internal var packetArrivalUptime: Double?
    private var _hrvClockAnchor: Double?
    private var _hrvClockSamples: Double = 0
    private var _hrvLastArrival: Double?
    private var _hrvWatchSince: Double?        //when the difference last moved: the one second of holding still runs from here
    private var _hrvWatchStart: Double = 0     //how far behind then, in samples
    private var _hrvWatchLow: Double = 0       //the least it has been behind since then
    private var _hrvWatchBegan: Double = 0     //when the 10 s began: the watch's start, a new low, or a silence of 1 s or more
    private var _hrvWatchFloor: Double = 0     //the least it has been behind in the whole watch
    private var _hrvWatchFloorBegan: Double = 0 //the floor when the 10 s began; a new low is 0.1 s under this
    private let hrvSilenceSeconds: Double = 0.3
    private let hrvBehindLimitSeconds: Double = 0.5
    private let hrvWatchSeconds: Double = 1.0
    ///False for the test data player, whose packets come at 60 samples a second on a timer: rules 2 and 3 are left out there.
    internal var reconcilesHRVClock = true

    private func applyPendingHRVReset() {
        _hrvLock.lock()
        let pending = _hrvPendingReset
        _hrvPendingReset = nil
        _hrvLock.unlock()
        guard let pending else { return }
        _hrvEngine.reset(sampleRate: pending.rate, rippleLimit: pending.rippleLimit)
        _hrvSampleRate = pending.rate
        _hrvClockAnchor = nil
        _hrvClockSamples = 0
        _hrvLastArrival = nil
        _hrvWatchSince = nil
        _hrvDeliveredUpdate = -1 //the first reading after a restart is always handed on, whatever its number
    }

    private func feedHRVEngine(_ samples: [Double]) {
        applyPendingHRVReset()
        guard !samples.isEmpty else { return }
        if reconcilesHRVClock, let arrival = packetArrivalUptime {
            let rate = _hrvSampleRate
            //rule 2: a silence
            let quiet = _hrvLastArrival.map { arrival - $0 } ?? 0
            let silence = quiet >= hrvSilenceSeconds
            let stall = quiet >= 1.0 //long enough that more may be lost than the watch has seen
            if silence { _hrvEngine.noteGap(samples: 0) }
            _hrvLastArrival = arrival
            //rule 3: the count
            if let anchor = _hrvClockAnchor {
                let behind = (arrival - anchor) * rate - _hrvClockSamples
                if behind > hrvBehindLimitSeconds * rate {
                    let isNew = _hrvWatchSince == nil
                    if isNew { _hrvWatchFloor = behind }
                    _hrvWatchFloor = min(_hrvWatchFloor, behind)
                    //the 10 s: from the start, from a new low of the whole watch (late samples
                    //are truly coming in; jitter only returns to the floor it had), or from a
                    //silence of a second or more
                    let newLow = behind < _hrvWatchFloorBegan - 0.1 * rate
                    if isNew || newLow || stall {
                        _hrvWatchBegan = arrival
                        if isNew || newLow { _hrvWatchFloorBegan = behind }
                    }
                    //the one second of holding still: from the start, or when it moves
                    let falling = behind < _hrvWatchStart - 0.1 * rate   //late samples are coming in
                    let risen = behind > _hrvWatchLow + 0.3 * rate       //more went missing, or a late delivery
                    if isNew || falling || risen {
                        _hrvWatchSince = arrival
                        _hrvWatchStart = behind
                        _hrvWatchLow = behind
                    } else {
                        _hrvWatchLow = min(_hrvWatchLow, behind)
                    }
                    var settled: Double?
                    if let since = _hrvWatchSince, arrival - since >= hrvWatchSeconds {
                        settled = _hrvWatchLow     //held still for a second: lost, as it stands
                    } else if arrival - _hrvWatchBegan >= 10.0 {
                        settled = _hrvWatchFloor   //never still, and no new low for 10 s: the floor is the loss
                    }
                    if let settled {
                        let missing = Int(settled)
                        _hrvEngine.noteGap(samples: missing)
                        _hrvClockSamples += Double(missing)
                        _hrvWatchSince = nil
                    } else if !silence {
                        //still watching: no beat is looked for in samples whose place in time
                        //is not yet known (a silence has just started the wave again already)
                        _hrvEngine.noteGap(samples: 0)
                    }
                } else {
                    _hrvWatchSince = nil
                    if behind < 0 {
                        _hrvClockSamples += behind
                    } else {
                        _hrvClockSamples += behind * min(1.0, Double(samples.count) / (20.0 * rate))
                    }
                }
            } else {
                _hrvClockAnchor = arrival
            }
        }
        for sample in samples { _hrvEngine.addSample(sample) }
        _hrvClockSamples += Double(samples.count)
    }

    ///Head movement (0 to 1, MuseAccel's value), so the engine can leave out beats near it.
    internal func addMovement(_ movement: Double) {
        applyPendingHRVReset()
        _hrvEngine.addMovement(movement)
    }

    /* A PPG packet was thrown away here (a delivery burst). Its samples of the detection
     channel are a hole of exactly that many: the engine's clock moves on by them, and its
     wave starts again, so no beat is timed across the hole. A packet of another channel
     (PPG1 and PPG3 on the older headsets) holds none of them and changes nothing. */
    internal func noteDiscarded(ppgPacket: MusePPGPacket) {
        applyPendingHRVReset()
        let missing = sensor.detectionSampleCount(in: ppgPacket)
        guard missing > 0 else { return }
        _hrvEngine.noteGap(samples: missing)
        if _hrvClockAnchor != nil { _hrvClockSamples += Double(missing) }
    }

    /* The engine's reading, once for each new one (every 5 s of signal, and once after a
     restart), else nil. Nothing while a possible hole is being watched (feedHRVEngine, rule
     3). If the stream stops during a watch, nothing more is handed on until it is back. */
    internal func takeNewHRVReading() -> PPGHRVReading? {
        applyPendingHRVReset()
        guard _hrvWatchSince == nil else { return nil }
        let reading = _hrvEngine.reading
        guard reading.update != _hrvDeliveredUpdate else { return nil }
        _hrvDeliveredUpdate = reading.update
        return reading
    }

    /* Manual heart-rate offset from the performer's UI. Beat strength is blended inside the
     analyzer, so the offset has to reach it there — adding the offset downstream only moves the
     BPM number, leaving beat strength (and the heartbeat note velocity it drives) deaf to it. */
    internal func set(heartRateOffsetBPM: Double) {
        _ppgAnalyzer.heartRateOffsetBPM = heartRateOffsetBPM
    }

    //HR-corrected HRV master curve, exposed so the app can persist it across sessions
    internal func hrvMasterCurveSnapshot() -> [Double] {
        return _ppgAnalyzer.masterCurveSnapshot()
    }

    internal func restoreHRVMasterCurve(_ snapshot: [Double]) {
        _ppgAnalyzer.restoreMasterCurve(snapshot)
    }

    internal var sensor: MusePPGSensor = MusePPGSensor(id: 0)
    private let _ppgAnalyzer: PPGAnalyzer = PPGAnalyzer()
    
    ///Forwarded to the respiration estimator (13 Oct 2026). 1 = recompute on every accepted sample, as before.
    internal func setRespirationRecomputeEverySamples(_ n: Int) {
        sensor.setRespirationRecomputeEverySamples(n)
    }
    
    // Peak detection state
    private var lastSample: Double = 0.0
    private var lastTimestamp: Double = 0.0
    
    private var lastBeatTime: Double = 0.0
    // Refractory = max(absolute floor, refractoryFraction × expected heartbeat interval). The
    // dicrotic notch / double-beat always lands at ~0.3–0.5× the RR interval, so a rate-relative
    // gate rejects it at any heart rate. The absolute floor (~170 bpm) is the ceiling for genuine
    // fast beats (kids/exercise) — though the analyzer's own 0.4s NN bound stops anything above
    // ~150 bpm from reaching a BPM reading, so 150 is the effective limit. Expected RR is the
    // robust median of recent accepted intervals, so a single double that slips in can't collapse
    // the gate (which is how the cascade started).
    private let refractoryFloor: Double = 0.353 // ~170 bpm absolute floor
    private let refractoryCeil: Double = 0.50  // ~120 bpm — cap so a polluted (every-other-beat)
                                               // median can't push the gate above real fast beats
    private let refractoryFraction: Double = 0.7
    private var recentIntervals: [Double] = [] // recent accepted beat intervals (seconds)
    private let recentIntervalsCap: Int = 8
    private var lastAcceptedBeatInterval: Double = 0.0
    private var prevAllowedHeartMetrics: Bool = true
    
    private var candidatePeakValue: Double = 0.0
    private var candidatePeakTime: Double = 0.0
    private var wasRising: Bool = false
    
    private var candidateTroughValue: Double = 0.0
    private var candidateTroughTime: Double = 0.0
    private var lastTroughValue: Double = 0.0
    private var lastTroughTime: Double = 0.0
    
    // dynamic threshold
    private var rollingMean: Double = 0.0
    private var rollingVar: Double = 0.0
    private var rollingCount: Int = 0

    // Detection now runs per-sample on a regular 64 Hz grid (was once per BLE packet on the
    // jittery Date() clock). EWMA factors are set from physical time constants so behavior is
    // defined by seconds, not sample rate:  alpha = 1 - exp(-(1/64) / tau)
    private let ppgSampleInterval: Double = 1.0 / 64.0
    private let alpha: Double = 0.025          // rolling-stats baseline, tau ~0.62s
    private let detectionAlpha: Double = 0.044 // beat smoothing, tau ~0.35s

    // extra smoothing for beat detection to reduce jaggedness / double hits
    private var detectionSample: Double = 0.0
    private var detectionInitialized = false

    private var secondLastSample: Double = 0.0 // for parabolic peak-time interpolation

    private var _detPrintCounter: Int = 0
    
    //buildStreams false (13 Oct 2026): beats are still detected from every sample, but the
    //waveform arrays in the returned streams are left empty. See MusePPGSensor.getStreams.
    internal func update(
        withPPGPacket: MusePPGPacket,
        allowsHeartMetrics: Bool = true,
        allowsRespMetrics: Bool = true,
        buildStreams: Bool = true
    ) -> MusePPGResult? {

        let streamsOrNil = sensor.getStreams(
            from: withPPGPacket,
            allowsRespMetrics: allowsRespMetrics,
            buildStreams: buildStreams
        )
        //the HRV engine takes every raw sample, valid streams or not (27 Dec 2026)
        feedHRVEngine(sensor.rawDetectionSamples)

        //are the streams valid? if not, no streams or heart events are returned
        guard let streams = streamsOrNil else {
            return nil
        }

        if !allowsHeartMetrics {
            // reset detection state so a stale rising edge doesn't fire a beat on resume
            wasRising = false
            if let last = streams.newSamples.last {
                lastSample = last.x
                secondLastSample = last.x
                lastTimestamp = last.t
                candidatePeakValue = last.x
                candidatePeakTime = last.t
                candidateTroughValue = last.x
                candidateTroughTime = last.t
            }
            // On the clean→blocked transition, emit a single -1 sentinel so the UI renders
            // a dash instead of stale heart values. Silent while it stays blocked.
            // hrvBaseline must be -1 too: its default (50) is a VALID neutral reading, and a
            // sentinel carrying it would feed the mixers fabricated data all through the block.
            let blockedEvent: MusePPGHeartEvent? = prevAllowedHeartMetrics
                ? MusePPGHeartEvent(bpm: -1, pulseStrength: -1, sdnn: -1, hrvBaseline: -1, rmssdMs: -1, hrvIndex: -1)
                : nil
            prevAllowedHeartMetrics = false
            return MusePPGResult(heartEvent: blockedEvent, streams: streams)
        }

        // Transitioning from noisy to clean: clear only the adaptive-minimum seed so it doesn't
        // block a higher post-workout rate. Do NOT wipe the HRV/BPM buffers — a brief blink
        // shouldn't throw away a minute of history. The one cross-noise gap interval is rejected
        // by the analyzer's 0.4–1.8s bound; sustained rate changes are handled by its regime
        // unstick. (Wiping here forced a cold-start rebuild that seeded SDNN with junk.)
        if !prevAllowedHeartMetrics {
            lastAcceptedBeatInterval = 0.0
            recentIntervals.removeAll() // re-establish the rate from scratch (e.g. post-workout)
        }
        prevAllowedHeartMetrics = true

        // Run detection per-sample over the detection channel's new 64 Hz samples, each carrying
        // a regular sample-clock time. Non-detection channels carry no newSamples — they only
        // refresh the display streams. (Rare to get two beats in one 6-sample packet; the last
        // one wins for the event returned this call.)
        var heartEvent: MusePPGHeartEvent? = nil
        for s in streams.newSamples {
            if let ev = processDetectionSample(rawX: s.x, t: s.t) {
                heartEvent = ev
            }
        }

        return MusePPGResult(heartEvent: heartEvent, streams: streams)
    }

    //sub

    /// Runs the peak-detection state machine for a single 64 Hz sample.
    private func processDetectionSample(rawX: Double, t: Double) -> MusePPGHeartEvent? {

        if detectionInitialized && t < lastTimestamp {
            resetDetectionState()
            _ppgAnalyzer.resetMetrics()
        }

        // beat-smoothing EMA
        let x: Double
        if detectionInitialized {
            detectionSample += detectionAlpha * (rawX - detectionSample)
            x = detectionSample
        } else {
            detectionSample = rawX
            detectionInitialized = true
            x = rawX
            lastSample = rawX
            secondLastSample = rawX
            lastTimestamp = t
        }

        // update rolling stats for threshold
        updateRollingStats(x)
        let noiseStd = sqrt(max(rollingVar, 1e-9))
        // sanity floor only — prominence + interval do the real gating; this just rejects
        // degenerate bumps far below baseline during signal dropouts
        let dynamicThreshold = rollingMean - 1.0 * noiseStd

        _detPrintCounter += 1
        if _detPrintCounter % 128 == 0 {
            // print(String(format: "PPG | x:%.3f  mean:%.3f  std:%.3f  thr:%.3f", x, rollingMean, noiseStd, dynamicThreshold))
        }

        // derivative sign
        let rising = (x > lastSample)

        // update candidate peak when rising
        if rising {
            if !wasRising {

                // start of a rising phase
                candidatePeakValue = x
                candidatePeakTime = t

                // start of a rising phase: we just came from a trough
                // lock in the last trough
                lastTroughValue = candidateTroughValue
                lastTroughTime = candidateTroughTime

            } else if x > candidatePeakValue {
                // still rising, new higher candidate
                candidatePeakValue = x
                candidatePeakTime = t
            }
        }

        // update trough candidate when falling ---
        if !rising {
            if wasRising {
                // start of a falling phase: we just came from a peak
                candidateTroughValue = x
                candidateTroughTime = t
            } else if x < candidateTroughValue {
                candidateTroughValue = x
                candidateTroughTime = t
            }
        }

        var heartEvent: MusePPGHeartEvent? = nil

        // if we were rising and now falling -> local max candidate
        if wasRising && !rising {

            // The local max is the previous sample. Refine its time to sub-sample precision by
            // fitting a parabola through (prev-prev, prev=peak, current). This trims the residual
            // 15.6ms grid quantization on top of removing the 94ms packet quantization + jitter.
            let peakTime = lastTimestamp
            let yL = secondLastSample
            let yP = lastSample
            let yR = x
            var refinedPeakTime = peakTime
            let denom = yL - 2.0 * yP + yR
            if denom < -1e-12 { // concave (true local max)
                var delta = 0.5 * (yL - yR) / denom
                if delta > 1.0 { delta = 1.0 } else if delta < -1.0 { delta = -1.0 }
                refinedPeakTime = peakTime + delta * ppgSampleInterval
            }

            let timeSinceLastBeat = refinedPeakTime - lastBeatTime
            // Rate-relative refractory: a fraction of the expected RR (robust median of recent
            // accepted intervals), floored at the absolute ceiling. Rejects the dicrotic notch /
            // double-beat (always at ~0.3–0.5× RR) at every heart rate, without a high flat floor
            // that would block genuine fast beats. Median (not the last interval) so one stray
            // double can't drag the gate down and start a cascade. Until ~3 beats establish the
            // rate, fall back to the bare floor so a fast rate can take hold from cold.
            let expectedRR = recentIntervals.count >= 3 ? medianInterval(recentIntervals) : 0.0
            let adaptiveMinimumInterval = expectedRR > 0
                ? min(refractoryCeil, max(refractoryFloor, expectedRR * refractoryFraction))
                : refractoryFloor

            let peakProminence = candidatePeakValue - lastTroughValue
            // measured on Muse 2/S: real beats show prominence 0.015–0.28, noise wiggles ≤0.010.
            // mostly-flat floor — heavy std scaling inflated the requirement right after motion
            // transients and blocked real beats on the descent
            //
            // Rhythm-aware relaxation: when a beat is overdue relative to the established
            // rhythm (e.g. head-lean drops contact pressure and collapses pulse amplitude),
            // drop the floor so weak-but-real beats are caught. Scoped to the overdue window
            // only, so steady-state detection is unaffected. The interval gate still prevents
            // double-counts.
            let overdueRef = expectedRR > 0 ? expectedRR : lastAcceptedBeatInterval
            let overdue = overdueRef > 0 && timeSinceLastBeat > overdueRef * 1.3
            let promFloor = overdue ? 0.006 : 0.012
            let minProminence = max(promFloor, noiseStd * 0.2)

            let passInterval   = timeSinceLastBeat >= adaptiveMinimumInterval
            let passThreshold  = candidatePeakValue > dynamicThreshold
            let passProminence = peakProminence >= minProminence

            if passInterval && passThreshold && passProminence {

                // Feed the expected-RR estimate only with plausible beat-to-beat intervals; a
                // gap-spanning interval (missed beats) isn't a real RR and would corrupt it.
                lastAcceptedBeatInterval = timeSinceLastBeat < 1.8 ? timeSinceLastBeat : 0.0
                if timeSinceLastBeat > 0.3 && timeSinceLastBeat < 1.8 {
                    recentIntervals.append(timeSinceLastBeat)
                    if recentIntervals.count > recentIntervalsCap { recentIntervals.removeFirst() }
                }
                lastBeatTime = refinedPeakTime

                let ppgAnalysis = _ppgAnalyzer.update(
                    at: refinedPeakTime,
                    amplitude: sensor.rawAmplitude
                )

                let bpm = ppgAnalysis.bpm
                // print(String(format: "BEAT | t:%.3f  interval:%.3fs  bpm:%.0f  hrv:%.0f raw:%.0f rmssd:%.0f rawRMSSD:%.0f nn:%d nnOK:%@ rel:%.2f  peak:%.3f  prom:%.3f  thr:%.3f",
                //              refinedPeakTime, timeSinceLastBeat, bpm,
                //              ppgAnalysis.sdnnMs,
                //              ppgAnalysis.rawSdnnMs,
                //              ppgAnalysis.rmssdMs,
                //              ppgAnalysis.rawRmssdMs,
                //              ppgAnalysis.nnCount,
                //              ppgAnalysis.didAcceptNNInterval ? "Y" : "N",
                //              ppgAnalysis.nnRelDiff,
                //              candidatePeakValue, peakProminence, dynamicThreshold))

                heartEvent = MusePPGHeartEvent(
                    bpm: bpm,
                    pulseStrength: ppgAnalysis.beatStrength,
                    sdnn: ppgAnalysis.sdnnMs,
                    hrvBaseline: ppgAnalysis.hrvBaseline,
                    rmssdMs: ppgAnalysis.rmssdMs,
                    hrvIndex: ppgAnalysis.hrvIndex
                )
            } else {
                var reasons: [String] = []
                if !passInterval   { reasons.append(String(format: "interval(%.3f<%.3f)", timeSinceLastBeat, adaptiveMinimumInterval)) }
                if !passThreshold  { reasons.append(String(format: "threshold(%.3f<%.3f)", candidatePeakValue, dynamicThreshold)) }
                if !passProminence { reasons.append(String(format: "prominence(%.3f<%.3f)", peakProminence, minProminence)) }
                /*print(String(format: "BEAT MISS | t:%.3f | %@ | expectedRR:%.3f | peak:%.3f | prom:%.3f | thr:%.3f",
                             refinedPeakTime,
                             reasons.joined(separator: " "),
                             expectedRR,
                             candidatePeakValue,
                             peakProminence,
                             dynamicThreshold))
                 */
                // print("MISS | \(reasons.joined(separator: " ")) | peak:\(String(format: "%.3f", candidatePeakValue))")
            }
        }

        wasRising = rising
        secondLastSample = lastSample
        lastSample = x
        lastTimestamp = t

        return heartEvent
    }

    private func medianInterval(_ arr: [Double]) -> Double {
        guard !arr.isEmpty else { return 0.0 }
        let sorted = arr.sorted()
        let mid = sorted.count / 2
        return sorted.count % 2 == 0 ? (sorted[mid - 1] + sorted[mid]) / 2.0 : sorted[mid]
    }

    private func updateRollingStats(_ x: Double) {
        // exponential moving mean/variance
        if rollingCount == 0 {
            rollingMean = x
            rollingVar = 0.0
            rollingCount = 1
        } else {
            let diff = x - rollingMean
            rollingMean += alpha * diff
            rollingVar = (1.0 - alpha) * (rollingVar + alpha * diff * diff)
        }
    }

    private func resetDetectionState() {
        lastSample = 0.0
        lastTimestamp = 0.0
        lastBeatTime = 0.0
        lastAcceptedBeatInterval = 0.0
        prevAllowedHeartMetrics = true

        candidatePeakValue = 0.0
        candidatePeakTime = 0.0
        wasRising = false

        candidateTroughValue = 0.0
        candidateTroughTime = 0.0
        lastTroughValue = 0.0
        lastTroughTime = 0.0

        rollingMean = 0.0
        rollingVar = 0.0
        rollingCount = 0

        detectionSample = 0.0
        detectionInitialized = false
        secondLastSample = 0.0
        _detPrintCounter = 0
    }
}
