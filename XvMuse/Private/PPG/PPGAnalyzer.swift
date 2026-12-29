import Foundation //for the HRV engine's filter maths, at the foot of this file (27 Dec 2026)

struct PPGAnalysisPacket {
    var bpm: Double        // bpm (smoothed)
    var sdnnMs: Double     // SDNN in ms
    var rmssdMs: Double    // RMSSD in ms
    var hrvIndex: Double   // 0–100 scaled HRV index (from RMSSD)
    var hrvBaseline: Double // 0–100 HR-corrected HRV: 50 = personal expected RMSSD at this HR
    var beatStrength: Double // 0–1 kick driver: flipped perfusion blended with normalized BPM
    var rawSdnnMs: Double
    var rawRmssdMs: Double
    var nnCount: Int
    var didAcceptNNInterval: Bool
    var nnRelDiff: Double

    init(
        bpm: Double,
        sdnnMs: Double,
        rmssdMs: Double,
        hrvIndex: Double,
        hrvBaseline: Double,
        beatStrength: Double,
        rawSdnnMs: Double,
        rawRmssdMs: Double,
        nnCount: Int,
        didAcceptNNInterval: Bool,
        nnRelDiff: Double
    ) {
        self.bpm = bpm
        self.sdnnMs = sdnnMs
        self.rmssdMs = rmssdMs
        self.hrvIndex = hrvIndex
        self.hrvBaseline = hrvBaseline
        self.beatStrength = beatStrength
        self.rawSdnnMs = rawSdnnMs
        self.rawRmssdMs = rawRmssdMs
        self.nnCount = nnCount
        self.didAcceptNNInterval = didAcceptNNInterval
        self.nnRelDiff = nnRelDiff
    }
}

class PPGAnalyzer {
    
    private var prevTimestamp: Double = 0
    private var bpms = RingBuffer<Double>(capacity: 12) // ~10s at 70 bpm
    private var nnIntervals = RingBuffer<Double>(capacity: 60) // seconds
    // parallel to nnIntervals: true if this interval is time-contiguous with the previous
    // stored one (no beat rejected between them). RMSSD skips diffs across a gap.
    private var nnContiguous = RingBuffer<Int>(capacity: 60)
    private var rejectedPrevNN = false
    // Consecutive outlier rejections. A sustained run means the heart rate genuinely shifted to
    // a new regime (sat down at 110 after exercise, exercise onset) and the buffer is stale —
    // rebuild around the new rate instead of locking on the old median forever.
    private var nnOutlierRun = 0
    private var bpmOutlierRun = 0
    private let nnRegimeRun = 6
    private let bpmRegimeRun = 4
    private let bootstrapRelTolerance = 0.30
    private let minIntervalsForHRV = 12
    private let initialHRVClampIntervals = 20
    private let initialSdnnClampMs: Double = 110.0
    private let initialRmssdClampMs: Double = 100.0
    private let hrvRiseSmoothing: Double = 0.12
    private let hrvFallSmoothing: Double = 0.28
    private var publishedSdnnMs: Double = 0.0
    private var publishedRmssdMs: Double = 0.0
    private var publishedPerfusion: Double = 0.0
    private let perfusionSmoothing: Double = 0.2

    // Blended beat strength (kick-drum driver). Optical amplitude is FLIPPED — it's high when
    // calm/vasodilated, low under exertion/vasoconstriction — then blended with normalized BPM
    // so "working harder" reads louder, with BPM tempering the amplitude's signal-quality
    // confound (loose band / cold also drop amplitude).
    // Max matches the analyzer's own 0.4s NN bound (150 bpm) — the fastest rate this pipeline
    // can ever measure, so a maxed-out heart reads full scale instead of pinning at 83%.
    private let strengthBpmMin: Double = 60.0
    private let strengthBpmMax: Double = 150.0
    private let strengthAmpWeight: Double = 0.5 // 0 = all BPM, 1 = all flipped-amplitude

    /* HR-CORRECTED HRV: THE MASTER CURVE.

     RMSSD is mathematically entangled with heart rate — as HR rises, beat-to-beat variability
     shrinks roughly exponentially for mechanical reasons, so a falling RMSSD can mean "stress"
     or just "heart sped up". Following Rudics et al. (Biomedicines 2025, 13:81), we learn this
     wearer's own RMSSD-vs-HR relationship (the "master curve") and report variability RELATIVE
     to it: how variable is this heart compared to what is normal FOR IT at this exact rate.

     The curve is a set of 5-BPM bins over 40-140 BPM, each holding a running mean of ln(RMSSD)
     observed at that rate. ln, because RMSSD-vs-HR is close to log-linear, ratios are the
     natural distance measure, and PPG outliers pull a log-mean far less than a linear one.
     The output index is 50 + 50·(lnRMSSD − expected)/ln2, clamped 0-100: 50 = right on the
     wearer's curve, 100 = twice the expected variability (relaxation), 0 = half (stress).
     Neutral 50 is reported until the curve has enough beats to be trustworthy.

     The curve can be snapshotted and restored, so the app can persist it across sessions —
     the longer it accumulates, the wider its HR coverage and the better the correction. */
    private let mcMinBpm: Double = 40.0
    private let mcBinWidthBpm: Double = 5.0
    private let mcBinCount: Int = 20                 // 40-140 BPM
    /* Each bin is a RUNNING MEAN (alpha = 1/n) with this floor on alpha once the bin matures.
     A fixed per-beat alpha would make the "baseline" a ~30-beat tracker of the current state —
     a sustained relaxation would teach the curve its own relaxed values within a minute and the
     index would self-cancel back to 50 while the state persisted. The running mean instead
     converges on the average across every visit to that heart rate. The floor keeps old data
     from freezing the curve forever, but must stay far slower than a session state: at 0.0003
     the mature half-life is ~2300 in-bin beats (~35 min at 65 BPM), so a 30-minute relaxation
     still keeps most of its index elevation while the curve absorbs it only gradually across
     sessions. (0.002 was measurably too fast — a 10-minute state lost ~70% of its reading.) */
    private let mcSmoothingFloor: Double = 0.0003
    private let mcMinTotalSamples: Int = 30          // beats before the index leaves neutral
    private let mcFullScaleLnRatio: Double = 0.693   // ln2: double/half spans the full index
    private var mcLnRmssd: [Double]                  // per-bin EMA of ln(RMSSD ms)
    private var mcCounts: [Double]                   // per-bin sample counts (Double for snapshots)

    init() {
        mcLnRmssd = Array(repeating: 0.0, count: mcBinCount)
        mcCounts = Array(repeating: 0.0, count: mcBinCount)
    }

    /* Performer's manual heart-rate offset, set from the diagnostic UI.

     The strengthBpmMax ceiling describes how fast a MEASURED heart can plausibly run. The offset
     is a deliberate override — someone reaching for more output than their resting body is
     giving them — so it is added on top of the capped measurement rather than being capped with
     it. Without that split, every widening of the ceiling would silently weaken the offset. */
    internal var heartRateOffsetBPM: Double = 0.0

    internal func update(at timestamp: Double, amplitude: Double) -> PPGAnalysisPacket {
        
        let beatLength = timestamp - prevTimestamp // seconds
        //print("beat length", beatLength)
        var didAcceptNNInterval = false
        var nnRelDiff = 0.0
        
        // Accept only plausible NN intervals based on absolute bounds. prevTimestamp > 0 skips the
        // first beat, whose beatLength = timestamp − 0 is a bogus interval (was reading ~90 bpm).
        if prevTimestamp > 0 && beatLength > 0.4 && beatLength < 1.8 { // ~33–150 bpm
            let instantBpm = 60.0 / beatLength

            // --- BPM buffer: reject gross outliers, but unstick on a sustained real HR change.
            // The 40% gate stops a single gap-beat (e.g. 34 bpm) polluting the average, but a
            // stale median (resting 70 in the buffer when you've sat down at 110) rejected every
            // real beat and locked the display. A sustained run of rejections = real shift.
            let bpmHistory = bpms.toArray()
            if bpmHistory.count >= 5 {
                let sorted = Array(bpmHistory.suffix(20)).sorted()
                let median = sorted[sorted.count / 2]
                if abs(instantBpm - median) / median < 0.40 {
                    bpms.append(instantBpm)
                    bpmOutlierRun = 0
                } else {
                    bpmOutlierRun += 1
                    if bpmOutlierRun >= bpmRegimeRun {
                        bpms = RingBuffer<Double>(capacity: 12)
                        bpms.append(instantBpm)
                        bpmOutlierRun = 0
                    }
                }
            } else {
                bpms.append(instantBpm)
            }

            // --- NN intervals (HRV). 15% median gate rejects detector artifacts; a sustained
            // run of rejections means the rate regime changed (post-workout, exercise onset) and
            // the window is stale — rebuild so SDNN reflects the new rate, not the old-vs-new
            // spread (which read as a falsely-high, clamped 110ms).
            if nnIntervals.count >= 5 {
                let recent = Array(nnIntervals.toArray().suffix(20)) // last 20 beats
                let sorted = recent.sorted()
                let median = sorted[sorted.count / 2]
                let relDiff = abs(beatLength - median) / median
                nnRelDiff = relDiff
                if relDiff < 0.15 {
                    nnIntervals.append(beatLength)
                    nnContiguous.append(rejectedPrevNN ? 0 : 1) // false if a beat was rejected since last accept
                    rejectedPrevNN = false
                    didAcceptNNInterval = true
                    nnOutlierRun = 0
                } else {
                    rejectedPrevNN = true
                    nnOutlierRun += 1
                    if nnOutlierRun >= nnRegimeRun {
                        rebuildNN(seed: beatLength)
                        didAcceptNNInterval = true
                    }
                }
            } else if let lastNN = nnIntervals.toArray().last {
                // Bootstrap (cold start / just after a rebuild): no median yet, but still reject
                // implausible doubled/gap intervals vs the previous accepted one — otherwise a
                // single missed-beat interval seeds the buffer and inflates SDNN for ~60 beats
                // (the junk that masqueraded as 110ms after every reset).
                let relDiff = abs(beatLength - lastNN) / lastNN
                nnRelDiff = relDiff
                if relDiff < bootstrapRelTolerance {
                    nnIntervals.append(beatLength)
                    nnContiguous.append(rejectedPrevNN ? 0 : 1)
                    rejectedPrevNN = false
                    didAcceptNNInterval = true
                    nnOutlierRun = 0
                } else {
                    rejectedPrevNN = true
                    nnOutlierRun += 1
                    if nnOutlierRun >= nnRegimeRun { // seed itself was junk — rebuild around current
                        rebuildNN(seed: beatLength)
                        didAcceptNNInterval = true
                    }
                }
            } else {
                // very first interval — nothing to vet against
                nnIntervals.append(beatLength)
                nnContiguous.append(1)
                rejectedPrevNN = false
                didAcceptNNInterval = true
            }
        }
        
        // --- SDNN (ms), detrended ---
        // Plain SDNN over a sliding window inflates whenever the heart rate is drifting (the
        // launch settle-down, post-cardio recovery): the monotonic ramp registers as "spread."
        // Subtract the linear trend first so SDNN reflects true variability (incl. breathing
        // RSA) regardless of a slow rate drift. At a steady rate the trend is flat → unchanged.
        var sdnnMs: Double = 0.0
        if nnIntervals.count >= minIntervalsForHRV {
            let sdSec = detrendedStdDev(nnIntervals.toArray())
            sdnnMs = sdSec * 1000.0
            if sdnnMs.isInfinite || sdnnMs.isNaN { sdnnMs = 0.0 }
        }
        
        // --- RMSSD (ms) ---
        var rmssdMs: Double = 0.0
        if nnIntervals.count >= minIntervalsForHRV {
            let arr = nnIntervals.toArray()
            let contig = nnContiguous.toArray()
            var diffsSqSum = 0.0
            var diffCount = 0
            for i in 1..<arr.count {
                // skip a successive diff that spans a rejected beat — arr[i] and arr[i-1]
                // are adjacent in the buffer but weren't consecutive in time
                if i < contig.count && contig[i] == 0 { continue }
                let diff = arr[i] - arr[i - 1]
                diffsSqSum += diff * diff
                diffCount += 1
            }
            if diffCount > 0 {
                let meanSq = diffsSqSum / Double(diffCount)
                let rmssdSec = sqrt(meanSq)
                rmssdMs = rmssdSec * 1000.0
            }
        }
        if rmssdMs.isInfinite || rmssdMs.isNaN { rmssdMs = 0.0 }

        let rawSdnnMs = sdnnMs
        let rawRmssdMs = rmssdMs

        sdnnMs = stabilizeHRV(
            raw: sdnnMs,
            published: publishedSdnnMs,
            sampleCount: nnIntervals.count,
            initialClamp: initialSdnnClampMs
        )
        rmssdMs = stabilizeHRV(
            raw: rmssdMs,
            published: publishedRmssdMs,
            sampleCount: nnIntervals.count,
            initialClamp: initialRmssdClampMs
        )
        publishedSdnnMs = sdnnMs
        publishedRmssdMs = rmssdMs
        
        
        // --- 0–100 HRV index from RMSSD ---
        let minHRV: Double = 10.0
        let maxHRV: Double = 100.0
        let clamped = max(minHRV, min(maxHRV, rmssdMs))
        let hrvIndex = (clamped - minHRV) / (maxHRV - minHRV) * 100.0

        // --- HR-corrected HRV vs the personal master curve ---
        // Feed the curve only on freshly-accepted, past-warm-up beats so rejected detections
        // and the clamped startup window never bend the baseline.
        let bpmForCurve = bpms.toArray().isEmpty ? 0.0 : bpms.toArray().reduce(0, +) / Double(bpms.count)
        if didAcceptNNInterval,
           nnIntervals.count >= initialHRVClampIntervals,
           rmssdMs > 1.0,
           bpmForCurve > 0 {
            feedMasterCurve(bpm: bpmForCurve, lnRmssd: log(rmssdMs))
        }
        let hrvBaseline = hrvBaselineIndex(bpm: bpmForCurve, rmssdMs: rmssdMs)
        logHRVIfDue(bpm: bpmForCurve, rmssdMs: rmssdMs, index: hrvBaseline)

        // --- perfusion (peripheral blood-volume pulse amplitude, raw optical envelope 0–1).
        // High when calm/warm/vasodilated, low under exertion/vasoconstriction. Stays local —
        // only the blended beatStrength leaves this class.
        if publishedPerfusion == 0.0 {
            publishedPerfusion = amplitude
        } else {
            publishedPerfusion += perfusionSmoothing * (amplitude - publishedPerfusion)
        }
        let perfusion = publishedPerfusion

        // --- BPM (smoothed) ---
        let bpmArray = bpms.toArray()
        // 65 = resting-ish seed shown before any real beat-to-beat interval lands (was 90).
        let averageBpm = bpmArray.isEmpty ? 65.0 : bpmArray.reduce(0, +) / Double(bpmArray.count)

        // --- blended beat strength (kick driver) ---
        // Flip perfusion (guarded: no-data 0 stays 0, not a full-blast 1), normalize BPM to
        // 0–1 over the resting→exertion band, then weighted-blend the two.
        let flippedPerfusion = perfusion > 0.0 ? (1.0 - perfusion) : 0.0
        let drivenBpm = min(averageBpm, strengthBpmMax) + heartRateOffsetBPM
        let normBpm = max(0.0, min(1.0, (drivenBpm - strengthBpmMin) / (strengthBpmMax - strengthBpmMin)))
        let beatStrength = strengthAmpWeight * flippedPerfusion + (1.0 - strengthAmpWeight) * normBpm

        // print(String(format: "  STR | str:%.2f  perfusion:%.2f (flip:%.2f)  bpm:%.0f",
        //              beatStrength, perfusion, flippedPerfusion, averageBpm))

        prevTimestamp = timestamp

        return PPGAnalysisPacket(
            bpm: averageBpm,
            sdnnMs: sdnnMs,
            rmssdMs: rmssdMs,
            hrvIndex: hrvIndex,
            hrvBaseline: hrvBaseline,
            beatStrength: beatStrength,
            rawSdnnMs: rawSdnnMs,
            rawRmssdMs: rawRmssdMs,
            nnCount: nnIntervals.count,
            didAcceptNNInterval: didAcceptNNInterval,
            nnRelDiff: nnRelDiff
        )
    }

    /// Standard deviation of the array after removing its linear trend (least-squares line).
    /// Strips slow heart-rate drift (settle-down, recovery ramp) that would otherwise inflate
    /// SDNN, leaving the true beat-to-beat + respiratory variability.
    private func detrendedStdDev(_ arr: [Double]) -> Double {
        let n = arr.count
        guard n >= 3 else { return Number.getStandardDeviation(ofArray: arr) }
        let nD = Double(n)
        let sumX = (nD - 1.0) * nD / 2.0
        let sumX2 = (nD - 1.0) * nD * (2.0 * nD - 1.0) / 6.0
        var sumY = 0.0, sumXY = 0.0
        for i in 0..<n {
            sumY += arr[i]
            sumXY += Double(i) * arr[i]
        }
        let denom = nD * sumX2 - sumX * sumX
        guard abs(denom) > 1e-12 else { return Number.getStandardDeviation(ofArray: arr) }
        let slope = (nD * sumXY - sumX * sumY) / denom
        let intercept = (sumY - slope * sumX) / nD
        var sumSq = 0.0
        for i in 0..<n {
            let resid = arr[i] - (slope * Double(i) + intercept)
            sumSq += resid * resid
        }
        return sqrt(sumSq / nD)
    }

    // Drop the stale NN window and reseed with the current interval. Used when a sustained run
    // of outliers shows the heart rate moved to a new regime. publishedSdnn is left alone so the
    // displayed value eases toward the new (low) SDNN rather than snapping.
    private func rebuildNN(seed: Double) {
        nnIntervals = RingBuffer<Double>(capacity: 60)
        nnContiguous = RingBuffer<Int>(capacity: 60)
        nnIntervals.append(seed)
        nnContiguous.append(1)
        rejectedPrevNN = false
        nnOutlierRun = 0
    }

    //deliberately leaves the master curve alone: it is the wearer's baseline, not session state
    internal func resetMetrics() {
        bpms = RingBuffer<Double>(capacity: 12)
        nnIntervals = RingBuffer<Double>(capacity: 60)
        nnContiguous = RingBuffer<Int>(capacity: 60)
        rejectedPrevNN = false
        nnOutlierRun = 0
        bpmOutlierRun = 0
        publishedSdnnMs = 0.0
        publishedRmssdMs = 0.0
        publishedPerfusion = 0.0
        prevTimestamp = 0
    }

    // MARK: Master curve (HR-corrected HRV)

    private func mcBinIndex(bpm: Double) -> Int {
        let index = Int((bpm - mcMinBpm) / mcBinWidthBpm)
        return min(max(index, 0), mcBinCount - 1)
    }

    private func feedMasterCurve(bpm: Double, lnRmssd: Double) {
        let bin = mcBinIndex(bpm: bpm)
        if mcCounts[bin] == 0 {
            mcLnRmssd[bin] = lnRmssd
        } else {
            //running mean: each new beat carries 1/n weight, floored so the curve never fully rigidifies
            let alpha = max(1.0 / (mcCounts[bin] + 1.0), mcSmoothingFloor)
            mcLnRmssd[bin] += alpha * (lnRmssd - mcLnRmssd[bin])
        }
        mcCounts[bin] += 1
    }

    /* Expected ln(RMSSD) at this heart rate. Interpolates between the nearest occupied bins on
     each side; at the edges of coverage it extends the outermost bin flat. A single-bin curve
     is still usable — it just reads as "vs your overall typical variability" until more of the
     HR range has been visited. */
    private func expectedLnRmssd(bpm: Double) -> Double? {
        let occupied = (0..<mcBinCount).filter { mcCounts[$0] > 0 }
        guard !occupied.isEmpty else { return nil }

        let bin = mcBinIndex(bpm: bpm)
        if mcCounts[bin] > 0 { return mcLnRmssd[bin] }

        let below = occupied.last(where: { $0 < bin })
        let above = occupied.first(where: { $0 > bin })
        switch (below, above) {
        case let (.some(b), .some(a)):
            let t = Double(bin - b) / Double(a - b)
            return mcLnRmssd[b] + t * (mcLnRmssd[a] - mcLnRmssd[b])
        case let (.some(b), nil):
            return mcLnRmssd[b]
        case let (nil, .some(a)):
            return mcLnRmssd[a]
        default:
            return nil
        }
    }

    private func hrvBaselineIndex(bpm: Double, rmssdMs: Double) -> Double {
        let total = mcCounts.reduce(0, +)
        guard total >= Double(mcMinTotalSamples),
              rmssdMs > 1.0,
              bpm > 0,
              let expected = expectedLnRmssd(bpm: bpm) else {
            return 50.0 // neutral until the curve (or this beat) is trustworthy
        }
        let lnRatio = log(rmssdMs) - expected
        let index = 50.0 + (lnRatio / mcFullScaleLnRatio) * 50.0
        return min(max(index, 0.0), 100.0)
    }

    ///HRV master-curve logging, ~every 5 s. Off — flip on when testing the HR correction.
    static let logHRV = false
    private var lastHRVLogTime: TimeInterval = 0

    private func logHRVIfDue(bpm: Double, rmssdMs: Double, index: Double) {
        guard Self.logHRV else { return }
        let now = Date().timeIntervalSince1970
        guard now - lastHRVLogTime >= 5.0 else { return }
        lastHRVLogTime = now

        let occupied = mcCounts.filter { $0 > 0 }.count
        let total = Int(mcCounts.reduce(0, +))
        let expected = expectedLnRmssd(bpm: bpm)
        let expectedMs = expected.map { exp($0) }
        print(String(
            format: "HRV | bpm %3.0f | rmssd %5.1fms | expected %@ | index %3.0f | bins %d/%d (%d beats)",
            bpm,
            rmssdMs,
            expectedMs.map { String(format: "%5.1fms", $0) } ?? "  --  ",
            index,
            occupied, mcBinCount, total
        ))
    }

    /* Persistence: first 20 values are the per-bin ln(RMSSD) EMAs, next 20 the sample counts.
     Restoring merges nothing — it replaces, so restore BEFORE the session generates data. */
    internal func masterCurveSnapshot() -> [Double] {
        return mcLnRmssd + mcCounts
    }

    internal func restoreMasterCurve(_ snapshot: [Double]) {
        guard snapshot.count == mcBinCount * 2 else { return }
        let values = Array(snapshot[0..<mcBinCount])
        let counts = Array(snapshot[mcBinCount..<(mcBinCount * 2)])
        guard values.allSatisfy({ $0.isFinite }), counts.allSatisfy({ $0.isFinite && $0 >= 0 }) else { return }
        mcLnRmssd = values
        mcCounts = counts
    }

    private func stabilizeHRV(raw: Double, published: Double, sampleCount: Int, initialClamp: Double) -> Double {
        guard sampleCount >= minIntervalsForHRV, raw > 0 else { return 0.0 }

        var candidate = raw

        /* WARM-UP IS SILENCE, NOT A CEILING (15 Oct 2026). Until initialHRVClampIntervals beats
           are in, the first readings were clamped to initialClamp, and the clamp itself was
           published: a session's first minute of HRV read exactly 100 ms in the record, a
           number that was never measured. Now nothing is published until the warm-up is
           over (0 means "not ready", as it does below the minimum), so the first HRV a
           session records is a real one. The clamp still bounds the first value after the
           warm-up, so the smoothing below never starts from a spike. */
        if sampleCount < initialHRVClampIntervals {
            return 0.0
        }
        if published <= 0 {
            candidate = min(candidate, initialClamp)
        }

        guard published > 0 else { return candidate }

        let maxAllowedRise = published + max(12.0, published * 0.25)
        candidate = min(candidate, maxAllowedRise)

        let smoothing = candidate > published ? hrvRiseSmoothing : hrvFallSmoothing
        return (published * (1.0 - smoothing)) + (candidate * smoothing)
    }
}

//MARK: - HRV ENGINE (27 Dec 2026)

/* THE HRV NUMBER, MEASURED THE STANDARD WAY (27 Dec 2026, Jason: "the HRV numbers are weird...
 come up with an excellent system that's industry standard").

 WHY A SECOND PATH. The beat detector in MusePPG times each beat at the top of a heavily
 smoothed wave. That is fine for the heartbeat sound and the heart rate, but 24 recorded
 sessions showed its beat times scatter by about 27 ms, which alone made RMSSD read about
 1.5 times the true value (45 ms stored against 30 ms true). The old value was also taken from
 the last 60 beats and republished on every beat, so it started from 20 beats and swung with
 every head movement. Nothing in PPGAnalyzer is changed: its bpm, beat strength and old HRV
 fields still go out as before for the apps that read them. This engine runs beside it on the
 raw optical samples and publishes the number an HRV product would.

 WHAT IT DOES, in order:
   1. Raw optical sample (light, so a heartbeat is a fall) is flipped and band-passed, 0.5 Hz
      to 5 Hz, on every headset, the low-pass in two sections so it falls away steeply.
      (Until 28 Dec 2026: one section, at 8 Hz on the Athena and 5 Hz on the older headsets.)
      ROOM LIGHT (28 Dec 2026). Mains lighting flickers at 120 Hz (100 Hz where the mains is
      50 Hz). When the headset sits a little loose that light reaches the sensor, and sampled
      at 64.27 Hz the 120 Hz flicker lands at 8.2 to 9.0 Hz, right beside the pulse band,
      where the old 8 Hz filter let most of it through. Found in other wearers' journeys: in a
      tenth of all 10 s blocks, and in one journey three quarters of them. Added to clean
      recordings as a test, a ripple there of only 5 percent of the pulse's power raised
      RMSSD by 18 to 73 percent, and the engine kept every reading. Two defences:
        - the steeper 5 Hz low-pass takes such a ripple down about six times further (and
          agrees with the offline reference at least as well: typical error 1.7 percent of a
          reading against 2.0);
        - THE RIPPLE GUARD: the energy between 6 and 11 Hz, taken before the low-pass, is
          compared with the pulse wave's own over about 2 s. Above rippleLimit the stretch is
          not a clean pulse: it counts as a gross artefact (point 4), and the beat shape does
          not learn from beats inside it. rippleLimit is 0.1 on the Athena and 0.2 on the
          older headsets: with no ripple that ratio sits at 0.003 to 0.03 on the Athena and
          at 0.01 to 0.07 on the Muse S (0.11 for a tenth of the time in the noisiest of 13
          recordings), and on clean recordings of either the guard took no readings away.
          With ripple added (ripple_cal4 and ripple_cal5 in the HRV deep dive):
            Athena, 120 Hz light (8.54 Hz): readings within 0.2 percent, and none once the
              ripple reached a fifth of the pulse's power; at 7.19 Hz within 1.3 percent.
            Older headsets, sampled at 64.0 Hz, where 120 and 200 Hz light both land at
              8.0 Hz: within 1.5 percent, and none from half the pulse's power up.
          Above 11 Hz the low-pass alone is enough (100 Hz light lands at 28 Hz and moved
          nothing at any strength).
        KNOWN LIMITS. A ripple close above the pulse band is caught late: at 6.5 Hz the
        reading was 1 percent high at a tenth of the pulse's power, and at a fifth 1 reading
        in 100 still came through, 22 percent high. A ripple inside the pulse band, under
        about 6 Hz, can be neither filtered nor told from the pulse this way (5.8 Hz at 5
        percent: reading 3 percent high). Mains light lands in neither place on a 60 Hz
        supply; the second harmonic of 50 Hz light (200 Hz) lands at 6.4 to 7.7 Hz on the
        Athena, and a dimmed lamp can pulse at any rate. In 102 recorded journeys a narrow
        line under 6 Hz that was not a harmonic of the pulse showed in under 1 percent of
        20 s blocks, and at over a twentieth of the pulse's power in 8 blocks of 6260.
   2. A beat candidate is the steepest point of each upstroke.
   3. Each candidate is measured on a cubic spline through the 64 Hz samples (about 1 ms
      steps): foot, peak, half height. The beat's TIME is where its whole upstroke best
      matches the median shape of the last 15 beats (template match). Against a careful
      offline reference this times beats to about 2 ms, and RMSSD lands within 0.3 ms.
   4. A beat is trusted only if its shape matches that median shape (0.90 or better), its
      height is within 0.4 to 2.5 times the recent median, and no gross artefact (a sample far
      outside the pulse) lies within 3 s of it.
   5. Intervals are taken only between two trusted neighbouring beats, then screened with the
      artefact rule of Lipponen and Tarvainen 2019 (the rule Kubios uses): missed beats, extra
      beats, ectopic pairs and lone long or short intervals are left out. Nothing is ever
      interpolated. Its thresholds follow the wearer's own variability, so deep breathing is kept.
      AT THE EDGES OF A RUN (28 Dec 2026): the rule clears or condemns a jump by the intervals
      around it, and the first and last interval of a run of trusted beats have a neighbour on
      one side only. A beat lost right beside a bad stretch gave a doubled interval there that
      passed, and one such interval doubled the reading for two minutes (found in other
      wearers' journeys: 26 sudden steps in 65 journeys, 16 after this). So an interval at
      the edge of a run is left out when the jump next to it is past the threshold.
   6. RMSSD is taken over the last 120 s from PAIRS of clean neighbouring intervals, and only
      from still moments: a pair is left out for 5 s after and 2 s before any second with real
      head movement. (The heart truly reacts to movement and beat timing is worse during it;
      still-only RMSSD is the steadier and more honest number.)
   7. The number is recomputed every 5 s, not on every beat.

 WHAT IT PUBLISHES (PPGHRVReading): rmssdMs, and a state:
   0  measuring: no value yet (under 60 s of this wearer, or under 45 usable pairs; 30 until
      28 Dec 2026: readings on 30 to 45 pairs stepped about twice as far from one to the next)
   1  settling: a value, but from under 120 s of data
   2  ready
   3  held: the last value, because the last 15 s gave no interval between two trusted beats
      (no readable pulse) or the window fell under 45 pairs; held for up to 60 s, then back to 0
 After 60 s with no such interval at all the engine takes the wearer as new: the 60 s wait
 starts again, the held value goes, and the artefact rule forgets the last wearer's variability.
 (The beat shape it matches against is the median of the last 15 beats whatever they looked
 like, so it follows a new wearer by itself within about 15 beats.)

 "Live" is about the pulse being readable, not about pairs arriving: while a wearer keeps
 moving with a readable pulse, no new pair is counted, and the value stays as it is until
 fewer than 45 pairs are left in the 120 s (about a minute and a quarter), then is held. Making
 it stricter (live only while counted pairs arrive) was tried on the 24 sessions: the value
 did not change and ready time fell from 90 to 81 percent, so it was left.

 TIME is the sample count over the sample rate. A hole in the stream (noteGap) moves that
 clock on by the samples that are missing, so the rules above see the hole's true length.
 Who reports holes: MusePPG (see "THE ENGINE'S CLOCK AGAINST REAL TIME" there). Packets
 thrown away in a delivery burst are counted exactly; a silence of 0.3 s or more in the
 stream starts the wave again; samples that never arrive are found by counting against
 real time once half a second or more is missing. While that count is being settled the
 wave is started again with every packet, so no beat is timed in samples whose place in
 time is not yet known.
 What is NOT seen: a loss with no silence of 0.3 s around it (a single lost notification of
 a few samples). The interval across it reads short by 16 ms a sample; the artefact rule
 catches it only if that is outside the wearer's own variability. Rare on a good link: in
 the 24 sessions, 22 lost nothing in mid recording, and the losses of the other two were
 long ones, which are seen.
 What is read wrongly: more than half a second of late samples that stands still for a
 second before coming in is taken as lost, and this clock is then ahead by that much for
 good. Not seen in the 24 sessions.

 The numbers below were chosen on the 24 sessions (Research/Odyssey/2026 12 27 HRV deep dive);
 the Python prototype there (scripts/proto_engine.py) is this code line for line, and this
 code was checked against it on all 24. Change both or neither. */

internal struct PPGHRVReading {
    ///RMSSD over the last 120 s, ms. 0 when there is no value.
    var rmssdMs: Double = 0
    ///0 measuring, 1 settling, 2 ready, 3 held. See PPGHRVEngine.
    var state: Int = 0
    ///Pairs of clean neighbouring intervals behind the value. With no value (state 0): the pairs in the window so far.
    var pairs: Int = 0
    ///The number of 5 s steps of the engine's clock since it started: a new reading has a new number, and
    ///12 steps are a minute. After a hole in the stream it moves on by the whole hole at once.
    var update: Int = 0
}

internal final class PPGHRVEngine {

    //MARK: Settings

    private let sub: Int = 16                    //fine grid steps per sample (about 1 ms)
    private let c1: Double = 0.13                //Lipponen and Tarvainen constants
    private let c2: Double = 0.17
    private let floorMs: Double = 30.0           //artefact threshold never below this
    private let thresholdDefaultMs: Double = 150.0 //threshold until 8 intervals of history exist
    private let qualityMin: Double = 0.90        //beat shape match needed
    private let ampLow: Double = 0.4             //beat height against the median of the last 15
    private let ampHigh: Double = 2.5
    private let grossTimes: Double = 2.0         //a sample further than this many beat heights from zero is a gross artefact
    private let grossPadSeconds: Double = 3.0
    private let moveThreshold: Double = 0.05     //mean movement of one second above this is a moving second
    private let moveBeforeSeconds: Double = 5.0  //a beat this soon after a moving second is not used
    private let moveAfterSeconds: Double = 2.0   //nor a beat this soon before one
    private let maxIntervalSeconds: Double = 2.6
    private let epochGapSeconds: Double = 60.0   //no interval between two trusted beats for this long: a new wearer
    private let windowSeconds: Double = 120.0
    private let updateSeconds: Double = 5.0
    private let readyAfterSeconds: Double = 60.0
    private let settledAfterSeconds: Double = 120.0
    private let minPairs: Int = 45               //30 until 28 Dec 2026
    private let lowPassHz: Double = 5.0          //two sections, every headset (28 Dec 2026; one section at 8 Hz on the Athena before)
    private let rippleFromHz: Double = 6.0       //the ripple guard listens from here...
    private let rippleToHz: Double = 11.0        //...to here: above it the low-pass removes a ripple before it can move a beat
    private let rippleSeconds: Double = 2.0      //over about this long
    private var rippleLimit: Double = 0.1        //ripple energy over this share of the wave's own: not a clean pulse. Set per headset in reset
    private let holdSeconds: Double = 60.0
    private let freshSeconds: Double = 15.0      //a value is live only while intervals between trusted beats keep arriving
    private let templateBeats: Int = 15

    //MARK: Output

    private(set) var reading = PPGHRVReading()

    /* For checking against the prototype only (the command line harness sets it): every measured
     beat's time, and whether it was trusted, once it has been judged. Nil in the app. */
    var onBeatJudged: ((_ time: Double, _ good: Bool) -> Void)?

    //MARK: State

    private var fs: Double = 64.0
    private var hp = Biquad()
    private var lp = Biquad()
    private var lp2 = Biquad()                   //the low-pass's second section (28 Dec 2026)
    private var rippleHigh = Biquad()            //the ripple guard's band: high-pass, then low-pass, on the signal before the low-pass
    private var rippleLow = Biquad()
    private var rippleStep: Double = 0           //share of the way per sample, for the two running energies
    private var rippleEnergy: Double = 0
    private var waveEnergy: Double = 0
    private var rippleLast: Int?                 //the last sample at which the guard was up
    private var n: Int = 0                       //samples taken
    private var x0: Double?
    private let ringSize = 512
    private var y: [Double]                      //filtered wave, ring by absolute index
    private var d: [Double]                      //its slope (central difference), ring by absolute index
    private var slopeHistory: [Double] = []      //last 10 s of slope, for the 95th percentile
    private var slopeHistoryCap = 640
    private var slopeHistoryMin = 128
    private var threshold: Double = .infinity
    private var k: Int = 21
    private let preSamples = 48                  //spline segment around a candidate, in samples
    private let postSamples = 64
    private var preFine = 0, postFine = 0, upFine = 0, footFine = 0, peakFine = 0
    private var qOffsets: [Double] = []          //the shape window, in samples from the beat time
    private var xOffsets: [Double] = []          //the matching window
    private var lagFine = 0                      //how far the match may slide, each way, in fine steps
    private var pending: [Int] = []              //candidates waiting for their later samples

    private struct TemplateBeat { var q: [Double]; var x: [Double]; var amp: Double }
    private var template: [TemplateBeat] = []
    private var ampReference: Double = 0

    private var gross: [(start: Double, end: Double)] = []
    private var moveSecond: Int?
    private var moveSum: Double = 0
    private var moveCount: Int = 0
    private var movingSeconds: [Double] = []     //mid times of moving seconds

    private struct Beat { var t: Double; var shapeOK: Bool }
    private var waiting: [Beat] = []             //measured, not yet old enough to judge
    private var previousBeat: (t: Double, good: Bool)?

    private struct Interval {
        var t: Double                            //when it ended, s
        var rr: Double                           //ms
        var dn: Double                           //step from the interval before, over its threshold
        var mn: Double                           //distance from the running median, over its threshold
        var med: Double
        var th2: Double
        var label: UInt8 = 0                     //0 clean, 1 ectopic, 2 missed, 3 extra, 4 long or short, 5 at the edge of a run with a jump beside it
        var decided = false
        var near: Bool                           //ended near head movement
        var first: Bool                          //first of its run: no clean interval before it
    }
    private var intervals: [Interval] = []
    private var runCount = 0                     //the current run is the last runCount intervals
    private var runDecided = 0                   //how many of the run are decided
    private var historyStep: [Double] = []       //last 91 interval steps (absolute)
    private var historyOff: [Double] = []        //last 91 distances from the median (absolute)
    private var historyRR: [Double] = []         //last 11 intervals
    private var epochStart: Double?
    private var lastIntervalTime: Double?
    private var nextUpdate = 0
    private var updateEvery = 320
    private var lastValid: Double?
    private var lastValidTime: Double = 0
    private var lastValidPairs = 0
    private var updates = 0
    private var detectFrom = 0                   //no beat candidate before this sample: the filters and the threshold settle first
    private var signalIsNew = true               //no sample taken since the start or the last hole

    //MARK: Set up

    init() {
        y = [Double](repeating: 0, count: 512)
        d = [Double](repeating: 0, count: 512)
        reset(sampleRate: 64.0, rippleLimit: 0.2)
    }

    /* Starts from nothing: a new connection or a new headset. sampleRate is the headset's true
     PPG rate: the Athena measured 64.27 Hz against the phone's clock in 22 sessions (64.266 to
     64.284), the older Muse S 64.007. rippleLimit is the ripple guard's threshold for this
     headset's sensor (28 Dec 2026; see ROOM LIGHT above): 0.1 on the Athena, 0.2 on the older
     headsets. Before that date the second argument was the low-pass corner, which is now the
     same for every headset. */
    func reset(sampleRate: Double, rippleLimit: Double) {
        fs = sampleRate
        self.rippleLimit = rippleLimit
        hp = Biquad(PPGHRVEngine.butterworth(highPass: true, cutoffHz: 0.5, sampleRate: fs))
        lp = Biquad(PPGHRVEngine.butterworth(highPass: false, cutoffHz: lowPassHz, sampleRate: fs))
        lp2 = Biquad(PPGHRVEngine.butterworth(highPass: false, cutoffHz: lowPassHz, sampleRate: fs))
        rippleHigh = Biquad(PPGHRVEngine.butterworth(highPass: true, cutoffHz: rippleFromHz, sampleRate: fs))
        rippleLow = Biquad(PPGHRVEngine.butterworth(highPass: false, cutoffHz: rippleToHz, sampleRate: fs))
        rippleStep = 1.0 / (rippleSeconds * fs)
        rippleEnergy = 0; waveEnergy = 0
        rippleLast = nil
        n = 0
        x0 = nil
        for i in 0..<ringSize { y[i] = 0; d[i] = 0 }
        slopeHistory.removeAll(keepingCapacity: true)
        slopeHistoryCap = Int(10 * fs)
        slopeHistoryMin = Int(2 * fs)
        threshold = .infinity
        k = Int(0.33 * fs)
        let s = Double(sub)
        preFine = Int((0.45 * fs * s).rounded())
        postFine = Int((0.70 * fs * s).rounded())
        upFine = Int(0.05 * fs * s)
        footFine = Int(0.40 * fs * s)
        peakFine = Int(0.62 * fs * s)
        let qFrom = -Int((0.25 * fs * 4).rounded()), qTo = Int((0.45 * fs * 4).rounded())
        qOffsets = (qFrom..<qTo).map { Double($0) / 4.0 }
        let xHalf = Int((0.16 * fs * s).rounded())
        xOffsets = (-xHalf...xHalf).map { Double($0) / s }
        lagFine = Int((0.080 * fs * s).rounded())
        pending.removeAll()
        template.removeAll()
        ampReference = 0
        gross.removeAll()
        moveSecond = nil; moveSum = 0; moveCount = 0
        movingSeconds.removeAll()
        waiting.removeAll()
        previousBeat = nil
        intervals.removeAll()
        runCount = 0; runDecided = 0
        historyStep.removeAll(); historyOff.removeAll(); historyRR.removeAll()
        epochStart = nil; lastIntervalTime = nil
        updateEvery = Int((updateSeconds * fs).rounded())
        nextUpdate = updateEvery
        lastValid = nil; lastValidTime = 0; lastValidPairs = 0
        updates = 0
        detectFrom = Int(3 * fs)
        signalIsNew = true
        reading = PPGHRVReading()
    }

    //MARK: Inputs

    ///One movement value (0 to 1) from the accelerometer path (MuseAccel), stamped with the PPG sample clock.
    func addMovement(_ movement: Double) {
        let second = Int(Double(n) / fs)
        if moveSecond == nil { moveSecond = second }
        if second != moveSecond {
            if moveCount > 0, moveSum / Double(moveCount) > moveThreshold, let was = moveSecond {
                movingSeconds.append(Double(was) + 0.5)
            }
            moveSecond = second; moveSum = 0; moveCount = 0
        }
        moveSum += movement; moveCount += 1
    }

    /* A HOLE IN THE STREAM: `samples` samples never reached the engine here (thrown away in a
     delivery burst, or never delivered). The clock moves on by that many, so every time rule
     sees the hole's true length, and the wave starts again from nothing: filters, threshold,
     candidates. Beats already measured stay, and so do the intervals, the beat shape and the
     held value; the time rules decide what a long hole does to them. No interval can span
     the hole: no beat is looked for in the first 3 s after it, and an interval may be 2.6 s
     at most. Cheap to call many times in a row (once per thrown-away packet). */
    func noteGap(samples: Int) {
        n += max(0, samples)
        detectFrom = n + Int(3 * fs)
        if signalIsNew { return }
        signalIsNew = true
        x0 = nil
        hp.clear(); lp.clear(); lp2.clear(); rippleHigh.clear(); rippleLow.clear()
        rippleEnergy = 0; waveEnergy = 0
        for i in 0..<ringSize { y[i] = 0; d[i] = 0 }
        slopeHistory.removeAll(keepingCapacity: true)
        threshold = .infinity
        pending.removeAll(keepingCapacity: true)
    }

    ///One raw optical sample of the detection channel.
    func addSample(_ x: Double) {
        guard x.isFinite else { noteGap(samples: 1); return } //not a number: a hole of one sample, or the filters would carry it for ever
        signalIsNew = false
        if x0 == nil { x0 = x }
        //flipped, so the upstroke rises. The first sample is taken off so the filters start at rest.
        let high = hp.step(-(x - (x0 ?? x)))
        let ripple = rippleLow.step(rippleHigh.step(high)) //6 to 11 Hz, taken before the low-pass (28 Dec 2026)
        let v = lp2.step(lp.step(high))
        let i = n
        //THE RIPPLE GUARD (28 Dec 2026, see ROOM LIGHT above): light ripple beside the pulse band moves the beat
        //times without changing the beat's shape enough to fail the shape match. Such a stretch is kept as a
        //gross stretch, so no beat within 3 s of it is trusted.
        rippleEnergy += rippleStep * (ripple * ripple - rippleEnergy)
        waveEnergy += rippleStep * (v * v - waveEnergy)
        if rippleLimit > 0, i >= detectFrom, rippleEnergy > rippleLimit * waveEnergy {
            let t = Double(i) / fs
            rippleLast = i
            if let last = gross.last, t - last.end < 0.5 { gross[gross.count - 1].end = t }
            else { gross.append((t, t)) }
        }
        y[i % ringSize] = v
        n += 1
        if i >= 2 {
            let j = i - 1 //the slope of the sample before, now that both its neighbours are known
            let dj = 0.5 * (y[i % ringSize] - y[(i - 2) % ringSize])
            d[j % ringSize] = dj
            slopeHistory.append(dj)
            if slopeHistory.count > slopeHistoryCap { slopeHistory.removeFirst() }
            if j % 32 == 0, slopeHistory.count >= slopeHistoryMin {
                let sorted = slopeHistory.sorted()
                let h = Double(sorted.count - 1) * 0.95
                let lo = Int(h), hi = min(sorted.count - 1, lo + 1)
                threshold = 0.45 * (sorted[lo] + (sorted[hi] - sorted[lo]) * (h - Double(lo)))
            }
            //is the sample k back the steepest within k either side?
            let c = j - k
            if c - k >= 1, c >= detectFrom {
                let dc = d[c % ringSize]
                if dc > threshold {
                    var isPeak = true
                    var q = c - k
                    while q < c { if d[q % ringSize] >= dc { isPeak = false; break }; q += 1 }
                    if isPeak {
                        q = c + 1
                        while q <= c + k { if d[q % ringSize] > dc { isPeak = false; break }; q += 1 }
                    }
                    if isPeak { pending.append(c) }
                }
            }
            //gross artefact: a sample far outside the pulse
            if ampReference > 0, abs(v) > grossTimes * ampReference {
                let t = Double(i) / fs
                if let last = gross.last, t - last.end < 0.5 { gross[gross.count - 1].end = t }
                else { gross.append((t, t)) }
            }
        }
        while let c = pending.first, i >= c + postSamples {
            pending.removeFirst()
            measure(candidate: c)
        }
        judge(now: Double(i) / fs)
        if n >= nextUpdate {
            //after a hole several 5 s marks may have passed at once: one recompute, and the count moves by all of them
            let periods = (n - nextUpdate) / updateEvery + 1
            updates += periods - 1
            nextUpdate += periods * updateEvery
            update(now: Double(n) / fs)
        }
    }

    //MARK: One beat

    private func measure(candidate c: Int) {
        let s0 = c - preSamples
        let count = preSamples + postSamples + 1
        var ys = [Double](repeating: 0, count: count)
        for i in 0..<count { ys[i] = y[(s0 + i) % ringSize] }
        let m = PPGHRVEngine.splineSecondDerivatives(ys)
        let s = Double(sub)
        let total = preFine + postFine
        var pos = [Double](repeating: 0, count: total)
        var yy = [Double](repeating: 0, count: total)
        var dd = [Double](repeating: 0, count: total)
        for q in 0..<total {
            pos[q] = Double(preSamples) + Double(q - preFine) / s
            let e = PPGHRVEngine.splineEvaluate(ys, m, pos[q])
            yy[q] = e.value; dd[q] = e.slope
        }
        //the steepest point, near the candidate
        var iu = preFine - upFine
        var best = dd[iu]
        var q = iu + 1
        while q < preFine + upFine { if dd[q] > best { best = dd[q]; iu = q }; q += 1 }
        var den = dd[iu - 1] - 2 * dd[iu] + dd[iu + 1]
        var shift = den < 0 ? 0.5 * (dd[iu - 1] - dd[iu + 1]) / den : 0.0
        let pUp = pos[iu] + shift / s
        //foot: the last place before the upstroke where the slope crosses from minus to plus
        var j = iu
        var limit = max(1, iu - footFine)
        while j > limit, dd[j] > 0 { j -= 1 }
        var pFoot = pos[j]
        var footFound = false
        if dd[j] <= 0, j < total - 1 {
            if dd[j + 1] != dd[j] { pFoot = pos[j] + (1.0 / s) * (-dd[j]) / (dd[j + 1] - dd[j]) }
            footFound = true
        }
        let yFoot = PPGHRVEngine.splineEvaluate(ys, m, pFoot).value
        //systolic peak: the first place after the upstroke where the slope crosses from plus to minus
        j = iu
        limit = min(total - 2, iu + peakFine)
        while j < limit, dd[j] > 0 { j += 1 }
        var pPeak = pos[j]
        if dd[j] <= 0, dd[j - 1] != dd[j] { pPeak = pos[j - 1] + (1.0 / s) * dd[j - 1] / (dd[j - 1] - dd[j]) }
        let yPeak = PPGHRVEngine.splineEvaluate(ys, m, pPeak).value
        let amp = yPeak - yFoot
        //half height on the upstroke
        let half = yFoot + 0.5 * amp
        let jf = max(0, Int((pFoot - pos[0]) * s))
        let jp = min(total - 1, Int((pPeak - pos[0]) * s) + 1)
        var pMid = pUp
        q = jf
        while q <= jp {
            if yy[q] >= half {
                if q > jf, yy[q] != yy[q - 1] { pMid = pos[q - 1] + (1.0 / s) * (half - yy[q - 1]) / (yy[q] - yy[q - 1]) }
                break
            }
            q += 1
        }
        var bad = !footFound || amp <= 0

        //the template match and the shape quality, against the median of the last beats
        let anchor = pMid
        let lagSamples = Double(lagFine) / s
        let loNeed = anchor + xOffsets[0] - lagSamples - 1
        let hiNeed = anchor + max(xOffsets[xOffsets.count - 1] + lagSamples, qOffsets[qOffsets.count - 1]) + 1
        let loQ = anchor + qOffsets[0] - 1
        let inside = loNeed >= 0 && loQ >= 0 && hiNeed <= Double(count - 1)
        if !inside { bad = true }
        var quality = 0.0
        var ampMedian = 0.0
        var pMatch = Double.nan
        if inside, template.count >= 3 {
            let mlen = xOffsets.count
            var tx = [Double](repeating: 0, count: mlen)
            var column = [Double](repeating: 0, count: template.count)
            for p in 0..<mlen {
                for b in 0..<template.count { column[b] = template[b].x[p] }
                tx[p] = PPGHRVEngine.median(column)
            }
            PPGHRVEngine.removeMean(&tx)
            let segCount = mlen + 2 * lagFine
            var seg = [Double](repeating: 0, count: segCount)
            for p in 0..<segCount {
                seg[p] = PPGHRVEngine.splineEvaluate(ys, m, anchor + xOffsets[0] + Double(p - lagFine) / s).value
            }
            let lags = 2 * lagFine + 1
            var cc = [Double](repeating: 0, count: lags)
            for lag in 0..<lags {
                var mean = 0.0
                for p in 0..<mlen { mean += seg[lag + p] }
                mean /= Double(mlen)
                var ww = 0.0, wt = 0.0
                for p in 0..<mlen {
                    let w = seg[lag + p] - mean
                    ww += w * w
                    wt += w * tx[p]
                }
                cc[lag] = wt / (ww.squareRoot() + 1e-12)
            }
            var si = 0
            for lag in 1..<lags where cc[lag] > cc[si] { si = lag }
            if si > 0, si < 2 * lagFine {
                den = cc[si - 1] - 2 * cc[si] + cc[si + 1]
                shift = den < 0 ? 0.5 * (cc[si - 1] - cc[si + 1]) / den : 0.0
                pMatch = anchor + (Double(si - lagFine) + shift) / s
            }
            for b in 0..<template.count { column[b] = template[b].amp }
            ampMedian = PPGHRVEngine.median(column)
            let qn = shape(ys, m, at: pMatch.isFinite ? pMatch : anchor)
            var tq = [Double](repeating: 0, count: qOffsets.count)
            for p in 0..<qOffsets.count {
                for b in 0..<template.count { column[b] = template[b].q[p] }
                tq[p] = PPGHRVEngine.median(column)
            }
            PPGHRVEngine.removeMean(&tq)
            var dot = 0.0, tt = 0.0
            for p in 0..<tq.count { dot += qn[p] * tq[p]; tt += tq[p] * tq[p] }
            quality = max(0.0, dot / (tt.squareRoot() + 1e-12))
        }
        let pFinal = pMatch.isFinite ? pMatch : anchor
        //the beat shape does not learn from a beat inside a ripple stretch (28 Dec 2026): the guard was up within the second before it, or since
        let rippled = rippleLast.map { $0 >= c - Int(fs) } ?? false
        if inside, !bad, !rippled {
            let qn = shape(ys, m, at: pFinal)
            var xw = [Double](repeating: 0, count: xOffsets.count)
            for p in 0..<xOffsets.count {
                xw[p] = PPGHRVEngine.splineEvaluate(ys, m, pFinal + xOffsets[p]).value / (amp + 1e-12)
            }
            template.append(TemplateBeat(q: qn, x: xw, amp: amp))
            if template.count > templateBeats { template.removeFirst() }
            ampReference = PPGHRVEngine.median(template.map(\.amp))
        }
        let ampRelative = ampMedian > 0 ? amp / ampMedian : Double.nan
        let time = (Double(s0) + (pMatch.isFinite ? pMatch : pMid)) / fs
        let shapeOK = !bad && quality >= qualityMin && ampRelative.isFinite
            && ampRelative >= ampLow && ampRelative <= ampHigh && pMatch.isFinite
        waiting.append(Beat(t: time, shapeOK: shapeOK))
    }

    ///The beat's shape around a point: mean removed, length one.
    private func shape(_ ys: [Double], _ m: [Double], at point: Double) -> [Double] {
        var q = [Double](repeating: 0, count: qOffsets.count)
        for p in 0..<qOffsets.count { q[p] = PPGHRVEngine.splineEvaluate(ys, m, point + qOffsets[p]).value }
        PPGHRVEngine.removeMean(&q)
        var qq = 0.0
        for v in q { qq += v * v }
        let norm = qq.squareRoot() + 1e-12
        for p in 0..<q.count { q[p] /= norm }
        return q
    }

    //MARK: Judging beats, once they are 4 s old

    private func nearMovement(_ t: Double) -> Bool {
        for h in movingSeconds {
            if (t - h >= 0 && t - h < moveBeforeSeconds) || (h - t >= 0 && h - t < moveAfterSeconds) { return true }
        }
        return false
    }

    private func judge(now: Double) {
        while let beat = waiting.first, now - beat.t >= grossPadSeconds + 1.0 {
            waiting.removeFirst()
            var good = beat.shapeOK
            for stretch in gross where stretch.start - grossPadSeconds <= beat.t && beat.t <= stretch.end + grossPadSeconds {
                good = false
                break
            }
            onBeatJudged?(beat.t, good)
            link(t: beat.t, good: good, near: nearMovement(beat.t))
        }
        var old = 0
        while old < gross.count, now - gross[old].end > 30.0 { old += 1 }
        if old > 0 { gross.removeFirst(old) }
        old = 0
        while old < movingSeconds.count, now - movingSeconds[old] > 30.0 { old += 1 }
        if old > 0 { movingSeconds.removeFirst(old) }
    }

    private func link(t: Double, good: Bool, near: Bool) {
        let previous = previousBeat
        previousBeat = (t, good)
        guard let p = previous, good, p.good, t - p.t > 0, t - p.t < maxIntervalSeconds else {
            closeRun()
            return
        }
        let rr = (t - p.t) * 1000.0
        if epochStart == nil || (lastIntervalTime.map { t - $0 > epochGapSeconds } ?? false) {
            //a new wearer, as far as the engine can tell (nothing usable for over a minute): the wait starts
            //again, the held value goes, and the artefact rule forgets the last wearer's variability
            epochStart = p.t
            lastValid = nil
            historyStep.removeAll(keepingCapacity: true)
            historyOff.removeAll(keepingCapacity: true)
            historyRR.removeAll(keepingCapacity: true)
        }
        let first = runCount == 0
        let step = first ? 0.0 : rr - intervals[intervals.count - 1].rr
        if !first {
            historyStep.append(abs(step))
            if historyStep.count > 91 { historyStep.removeFirst() }
        }
        let th1 = historyStep.count >= 8 ? max(5.2 * PPGHRVEngine.quartileDeviation(historyStep), floorMs) : thresholdDefaultMs
        historyRR.append(rr)
        if historyRR.count > 11 { historyRR.removeFirst() }
        let med = PPGHRVEngine.median(historyRR)
        var off = rr - med
        if off < 0 { off = 2.0 * off }
        historyOff.append(abs(off))
        if historyOff.count > 91 { historyOff.removeFirst() }
        let th2 = historyOff.count >= 8 ? max(5.2 * PPGHRVEngine.quartileDeviation(historyOff), floorMs) : thresholdDefaultMs
        intervals.append(Interval(t: t, rr: rr, dn: step / th1, mn: off / th2, med: med, th2: th2, near: near, first: first))
        runCount += 1
        lastIntervalTime = t
        if runCount == 2, abs(step / th1) > 1, intervals[intervals.count - 2].label == 0 {
            //THE FIRST INTERVAL OF A RUN (28 Dec 2026). The rule judges an interval by the jump INTO it, and
            //the first one has none: a beat lost right after a bad stretch gave a doubled first interval
            //that passed, and the jump out of it was counted as variability. A jump past the threshold
            //straight after it cannot be told apart from that, so the first interval is not used.
            intervals[intervals.count - 2].label = 5
        }
        decide(closing: false)
    }

    ///The step of the run's k-th interval over its threshold; 0 outside the run.
    private func runStep(_ index: Int) -> Double {
        guard index >= 0, index < runCount else { return 0 }
        return intervals[intervals.count - runCount + index].dn
    }

    /* The artefact rule, after Lipponen and Tarvainen 2019. An interval is decided once two
     later ones exist (the rule looks two ahead), or when its run ends. */
    private func decide(closing: Bool) {
        let base = intervals.count - runCount
        while runDecided < runCount, closing || runDecided + 2 < runCount {
            let i = runDecided
            runDecided += 1
            if intervals[base + i].decided { continue }
            intervals[base + i].decided = true
            let r = intervals[base + i]
            let s11 = r.dn
            let s12 = s11 > 0 ? max(runStep(i - 1), runStep(i + 1)) : min(runStep(i - 1), runStep(i + 1))
            let ectopic = (s11 > 1 && s12 < -c1 * s11 - c2) || (s11 < -1 && s12 > -c1 * s11 + c2)
            if ectopic {
                intervals[base + i].label = 1
                if i > 0, intervals[base + i - 1].label == 0 { intervals[base + i - 1].label = 1 }
            } else if abs(r.dn) > 1 || abs(r.mn) > 3 {
                let s21 = r.dn
                let s22 = s21 >= 0 ? min(runStep(i + 1), runStep(i + 2)) : max(runStep(i + 1), runStep(i + 2))
                let longShort = (s21 > 1 && s22 < -1) || (s21 < -1 && s22 > 1) || abs(r.mn) > 3
                if longShort {
                    if abs(r.rr / 2 - r.med) < r.th2 {
                        intervals[base + i].label = 2
                    } else if i + 1 < runCount, abs(r.rr + intervals[base + i + 1].rr - r.med) < r.th2 {
                        intervals[base + i].label = 3
                        intervals[base + i + 1].label = 3
                        intervals[base + i + 1].decided = true
                    } else {
                        intervals[base + i].label = 4
                    }
                }
            }
            if closing, i == runCount - 1, intervals[base + i].label == 0, abs(r.dn) > 1 {
                //THE LAST INTERVAL OF A RUN (28 Dec 2026). A jump past the threshold is cleared or condemned
                //by what the NEXT intervals do, and here there are none (the next beat was bad or too far
                //off): a beat lost just before a bad stretch gave a doubled last interval that was counted.
                intervals[base + i].label = 5
            }
        }
        prune()
    }

    private func closeRun() {
        if runCount > 0 { decide(closing: true) }
        runCount = 0
        runDecided = 0
        prune()
    }

    ///Keeps the last 200 s of intervals (the window is 120 s), never cutting into the run's undecided end.
    private func prune() {
        guard intervals.count > 64, let newest = intervals.last?.t else { return }
        let keepFromRun = intervals.count - runCount + max(0, runDecided - 2)
        var cut = 0
        while cut < keepFromRun, cut < intervals.count - 1, newest - intervals[cut].t > 200.0 { cut += 1 }
        if cut >= 32 { intervals.removeFirst(cut) }
    }

    //MARK: The number, every 5 s

    ///RMSSD over pairs of clean neighbouring intervals that both end inside the last windowSeconds, still moments only.
    private func window(now: Double) -> (rmssd: Double, pairs: Int) {
        var sum = 0.0
        var pairs = 0
        var previousRR: Double?
        for r in intervals {
            let usable = r.t > now - windowSeconds && r.t <= now && r.decided && r.label == 0
            if usable, let before = previousRR, !r.first, !r.near {
                let step = r.rr - before
                sum += step * step
                pairs += 1
            }
            previousRR = usable ? r.rr : nil
        }
        return (pairs > 0 ? (sum / Double(pairs)).squareRoot() : 0, pairs)
    }

    private func update(now: Double) {
        if let last = lastIntervalTime, now - last > epochGapSeconds { epochStart = nil }
        let age = epochStart.map { now - $0 } ?? 0
        let w = window(now: now)
        updates += 1
        let fresh = lastIntervalTime.map { now - $0 <= freshSeconds } ?? false
        var state = 0
        var value = 0.0
        if age >= readyAfterSeconds, w.pairs >= minPairs, fresh {
            value = w.rmssd
            state = age >= settledAfterSeconds ? 2 : 1
            lastValid = w.rmssd
            lastValidTime = now
            lastValidPairs = w.pairs
        } else if let held = lastValid, now - lastValidTime <= holdSeconds {
            value = held
            state = 3
        }
        //held: the pairs behind the value shown, not the thin window that caused the hold
        reading = PPGHRVReading(rmssdMs: value, state: state, pairs: state == 3 ? lastValidPairs : w.pairs, update: updates)
    }

    //MARK: Maths

    private struct Biquad {
        var b0 = 1.0, b1 = 0.0, b2 = 0.0, a1 = 0.0, a2 = 0.0
        var z1 = 0.0, z2 = 0.0
        init() {}
        init(_ c: (b0: Double, b1: Double, b2: Double, a1: Double, a2: Double)) {
            b0 = c.b0; b1 = c.b1; b2 = c.b2; a1 = c.a1; a2 = c.a2
        }
        mutating func clear() { z1 = 0; z2 = 0 }
        mutating func step(_ x: Double) -> Double {
            let out = b0 * x + z1
            z1 = b1 * x - a1 * out + z2
            z2 = b2 * x - a2 * out
            return out
        }
    }

    ///A 2nd-order Butterworth section (bilinear, prewarped).
    private static func butterworth(highPass: Bool, cutoffHz: Double, sampleRate: Double) -> (b0: Double, b1: Double, b2: Double, a1: Double, a2: Double) {
        let w0 = 2.0 * Double.pi * cutoffHz / sampleRate
        let cw = cos(w0), sw = sin(w0)
        let alpha = sw / (2.0 * (1.0 / 2.0.squareRoot()))
        let a0 = 1.0 + alpha
        let b0, b1, b2: Double
        if highPass {
            b0 = (1.0 + cw) / 2.0; b1 = -(1.0 + cw); b2 = (1.0 + cw) / 2.0
        } else {
            b0 = (1.0 - cw) / 2.0; b1 = 1.0 - cw; b2 = (1.0 - cw) / 2.0
        }
        return (b0 / a0, b1 / a0, b2 / a0, (-2.0 * cw) / a0, (1.0 - alpha) / a0)
    }

    ///Natural cubic spline through equally spaced points (spacing 1): the second derivatives at the points.
    private static func splineSecondDerivatives(_ y: [Double]) -> [Double] {
        let n = y.count
        var m = [Double](repeating: 0, count: n)
        guard n >= 3 else { return m }
        var cp = [Double](repeating: 0, count: n)
        var dp = [Double](repeating: 0, count: n)
        for i in 1..<(n - 1) {
            let rhs = 6.0 * (y[i - 1] - 2.0 * y[i] + y[i + 1])
            let den = 4.0 - cp[i - 1]
            cp[i] = 1.0 / den
            dp[i] = (rhs - dp[i - 1]) / den
        }
        var i = n - 2
        while i >= 1 {
            m[i] = dp[i] - cp[i] * m[i + 1]
            i -= 1
        }
        return m
    }

    ///The spline's value and slope at a position, in samples from the segment's start.
    private static func splineEvaluate(_ y: [Double], _ m: [Double], _ position: Double) -> (value: Double, slope: Double) {
        let i = min(max(Int(position.rounded(.down)), 0), y.count - 2)
        let u = position - Double(i)
        let a = 1.0 - u
        let value = a * y[i] + u * y[i + 1] + ((a * a * a - a) * m[i] + (u * u * u - u) * m[i + 1]) / 6.0
        let slope = (y[i + 1] - y[i]) + (-(3.0 * a * a - 1.0) * m[i] + (3.0 * u * u - 1.0) * m[i + 1]) / 6.0
        return (value, slope)
    }

    private static func removeMean(_ values: inout [Double]) {
        guard !values.isEmpty else { return }
        var sum = 0.0
        for v in values { sum += v }
        let mean = sum / Double(values.count)
        for i in 0..<values.count { values[i] -= mean }
    }

    private static func median(_ values: [Double]) -> Double {
        let a = values.sorted()
        let n = a.count
        guard n > 0 else { return 0 }
        return n % 2 == 1 ? a[n / 2] : 0.5 * (a[n / 2 - 1] + a[n / 2])
    }

    ///Half the distance between the 25th and 75th percentile (linear interpolation between ranks).
    private static func quartileDeviation(_ values: [Double]) -> Double {
        let a = values.sorted()
        let n = a.count
        guard n > 0 else { return 0 }
        func percentile(_ p: Double) -> Double {
            let h = Double(n - 1) * p
            let lo = Int(h.rounded(.down)), hi = min(n - 1, lo + 1)
            return a[lo] + (a[hi] - a[lo]) * (h - Double(lo))
        }
        return (percentile(0.75) - percentile(0.25)) / 2.0
    }
}
