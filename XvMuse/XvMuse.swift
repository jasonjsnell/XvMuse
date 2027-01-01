//
//  XvMuse.swift
//  XvMuse
//
//  Created by Jason Snell on 6/14/20.
//  Copyright © 2020 Jason Snell. All rights reserved.
//
// UInt8  255
// UInt16 65535
// UInt32 4294967295

import Foundation
import CoreBluetooth
import XvSensors
import XvEEG

public enum XvMuseBluetoothState: Equatable {
    case unknown
    case resetting
    case unsupported
    case unauthorized
    case poweredOff
    case poweredOn

    internal init(managerState: CBManagerState) {
        switch managerState {
        case .poweredOn:
            self = .poweredOn
        case .poweredOff:
            self = .poweredOff
        case .unsupported:
            self = .unsupported
        case .unauthorized:
            self = .unauthorized
        case .resetting:
            self = .resetting
        case .unknown:
            self = .unknown
        @unknown default:
            self = .unknown
        }
    }

    public var canScan: Bool {
        self == .poweredOn
    }
}

/* How the FFT decides when a sensor's next epoch is due (13 Oct 2026, additive). See
 XvMuse.setEpochGate. The default, .time(seconds: XvMuseConstants.EPOCH_REFRESH_TIME), is
 what every app had before. .samples(n) releases an epoch every n samples, which makes the
 FFT cadence a function of the data alone (XvMuseConstants.EPOCH_REFRESH_SAMPLES). */
public enum XvMuseEpochGate {
    case time(seconds: Double)
    case samples(Int)
}

//another object or a view controller that can listen to this class's updates
public protocol XvMuseDelegate:AnyObject {
    
    //post FFT PSD
    func didReceive(linearSpectrum:[Double])
    func didReceive(frontLinearSpectrum:[Double])
    func didReceive(detailLinearSpectrum:[Double])
    
    //ML and state detection
    func didReceiveQuiet(_ quiet: Double)
    func didReceiveML(noise: Double, tension: Double, blink: Double, clean: Double)
    func didReceiveSensorNoise(tp9: Double, af7: Double, af8: Double, tp10: Double)
    func didReceiveEEGPosition(deltaPan: Double, thetaPan: Double, alphaPan: Double, betaPan: Double, gammaPan: Double, deltaX: Double, deltaY: Double, thetaX: Double, thetaY: Double, alphaX: Double, alphaY: Double, betaX: Double, betaY: Double, gammaX: Double, gammaY: Double)
    func didReceiveBrainwaveState(meditation: Double, focus: Double, dreamy: Double)
    func didReceiveGammaFocus(_ score: Double)
    func didReceiveBrainwaveDimensions(tiltHz: Double, steadiness: Double, intensity: Double, spreadHz: Double, confidence: Double, rhythmHz: Double, rhythmSlowHz: Double)
    func didReceiveStateTuningReadout(_ readout: [String: Double])
    func didReceiveEEGNoteTrigger(_ trigger: XvEEGNoteTrigger)
    ///A band trigger's note off (7 Oct 2026, additive; see XvEEGNoteTriggerDelegate).
    func didReceiveEEGNoteOff(band: XvEEGBand)
    func didReceiveEEGBufferProgress(samples: Int, total: Int, progress: Double)
    ///The processing load level changed (13 Oct 2026, additive): 0 full, 1 lean x2, 2 lean x4,
    ///3 catch-up. See XvMuse.processingLoadLevel. Called on the processing queue.
    func didChangeProcessingLoadLevel(_ level: Int, queueWaitSeconds: Double)
    
    //brainwaves
    func didReceiveBrainwave(delta: Double, theta: Double, alpha: Double, beta: Double, gamma: Double)
    func didReceiveBrainwaveHistory(deltaHistory: [Double], thetaHistory: [Double], alphaHistory: [Double], betaHistory: [Double], gammaHistory: [Double])
    
    //alpha synchrony (left right hemisphere
    func didReceive(faa:Double)
    
    //heart
    func didReceive(ppgStreams:XvPPGStreams)
    func didReceive(ppgHeartEvent:XvPPGHeartEvent)
    ///The HRV reading (27 Dec 2026, additive): RMSSD over the last 120 s, sent every 5 s of PPG signal
    ///whether or not heart events are going out. See XvHRVReading. Called on the processing queue.
    func didReceive(hrvReading:XvHRVReading)
    
    //motion, battery, command
    func didReceive(accelPacket:XvAccelPacket)
    func didReceive(batteryPacket:XvBatteryPacket)
    func didReceive(commandResponse:[String:Any])
    
    //bluetooth connection updates
    func museIsAttemptingConnection()
    func museIsConnecting()
    func museDidConnect()
    func museDidDisconnect()
    func museLostConnection()
    func didFindNearby(muses: [CBPeripheral])
    func didReceiveBluetoothState(_ bluetoothState: XvMuseBluetoothState, message: String)
    
}

public extension XvMuseDelegate {
    func didReceiveGammaFocus(_ score: Double) {}
    func didReceiveStateTuningReadout(_ readout: [String: Double]) {}
    func didReceive(frontLinearSpectrum:[Double]) {}
    func didReceive(detailLinearSpectrum:[Double]) {}
    func didReceiveBrainwaveDimensions(tiltHz: Double, steadiness: Double, intensity: Double, spreadHz: Double, confidence: Double, rhythmHz: Double, rhythmSlowHz: Double) {}
    func didReceiveEEGNoteTrigger(_ trigger: XvEEGNoteTrigger) {}
    func didReceiveEEGNoteOff(band: XvEEGBand) {}
    func didReceiveEEGBufferProgress(samples: Int, total: Int, progress: Double) {}
    func didReceiveBluetoothState(_ bluetoothState: XvMuseBluetoothState, message: String) {}
    func didChangeProcessingLoadLevel(_ level: Int, queueWaitSeconds: Double) {}
    func didReceive(hrvReading:XvHRVReading) {}
}

//MARK: - PACKETS -
//data objects that get sent to the observer when updates come in from the headband

/* Each time the Muse headband fires off an EEG sensor update (order is: tp10 af8 tp9 af7),
the XvMuse class puts that data into MuseEEGPackets
and sends it here to create a streaming buffer, slice out epoch windows, and return Fast Fourier Transformed array of frequency data
       
       ch1     ch2     ch3     ch4  < EEG sensors tp10 af8 tp9 af7
                       ---     ---
0:00    p       p     | p |   | p | < MuseEEGPacket is one packet of a 12 sample EEG reading, index, timestamp, channel ID
0:01    p       p     | p |    ---
0:02    p       p     | p |     p
0:03    p       p     | p |     p
0:04    p       p     | p |     p
0:05    p       p     | p |     p
                       ___

                        ^ DataBuffer of streaming samples. Each channel has it's own buffer
*/

internal class MusePacket {
    
    internal var packetIndex:UInt16 = 0
    internal var sensor:Int = 0 // 0 to 4: tp10 af8 tp9 af7 aux
    internal var timestamp:Double = 0 // milliseconds since packet creation
    internal var samples:[Double] = [] // 12 samples of EEG sensor data
    
    internal init(packetIndex:UInt16, sensor:Int, timestamp:Double, samples:[Double]){
        self.packetIndex = packetIndex
        self.sensor = sensor
        self.timestamp = timestamp
        self.samples = samples
    }
}

//MARK: - EEG / PPG
internal class MuseEEGPacket:MusePacket {}
internal class MusePPGPacket:MusePacket {}

//MARK: - Battery
internal struct MuseBattery {
    internal var packetIndex:UInt16 = 0
    internal var percentage:Int16 = 0
    internal var raw:[UInt16] = []
}

//MARK: - MUSE -
/* ACCESS LEVELS IN THIS FRAMEWORK
 Checked 17 Sep 2026. XvMuse is imported by roughly 25 projects: the current
 Odyssey app plus a decade of performance apps from desktop 1.0 through 2.0.3
 and mobile 2.0 to 2.2. That history is why the access levels look untidy.

 The intended public API is the Xv-prefixed set: XvMuse, XvMuseDelegate,
 XvMuseRawDataObserver, XvMuseConstants, XvMuseBluetoothState and
 XvEEGStateTuningParameter.

 Several utility types inside Private/ are also public and must stay that way,
 because those older projects call them directly: Number (161 files), JSON,
 Bytes, PeakDetector (dead inside this framework but live for the desktop apps),
 BluetoothConstants, XvBluetooth and XvBluetoothDelegate. MuseBluetooth is
 public because XvMuse.bluetooth is public and the app calls disconnect() on it.
 Narrowing any of those is a breaking change to that archive, not a tidy-up.

 The FFT types (DataStream, Epoch, FFTResult, FFTResultSet, FFTManager) and
 RingBuffer were public but used nowhere outside this framework, so they are
 now internal. The folder name "Private" is aspirational, not enforced. */

public class XvMuse:MuseBluetoothObserver, ParserAthenaDelegate, EEGMLManagerDelegate, EEGStateAnalyzerDelegate, XvEEGNoteTriggerDelegate {

    //MARK: - vars

    /* Receives commands from the view controller (like keyDown), translates and sends them to the Muse, and receives data back via parse(bluetoothCharacteristic func */
    public var bluetooth:MuseBluetooth
    
    //this class does generic EEG processing
    public let eeg:XvmEEG
    
    //the view controller that receives EEG, accel, PPG, etc updates
    public weak var delegate:XvMuseDelegate?
    
    //device version
    private var deviceName:XvDeviceName? { //.muse2
        //every identification, provisional or final, goes to the raw archive so each
        //file can say which headset produced it (see didIdentifyDevice)
        didSet {
            if let deviceName { rawDataObserver?.didIdentifyDevice(deviceName) }
            offDetector.setDevice(isAthena: deviceName == .museAthena) //measuring ceiling differs
        }
    }
    private var majorVersion:String? //"Muse"
    private var minorVersion:String? //1, 2, Athena

    /* The identified headset model, for app-side per-device calibration (terrain display gain,
     EQ resting offsets). .unknown until Bluetooth discovery resolves it; the Athena resolves a
     beat after the provisional Muse S guess, so poll on a data callback rather than caching at
     connect. */
    public var connectedDeviceName: XvDeviceName { deviceName ?? .unknown }

    ///True when the headset is judged to be off the head (sensors maxed out, see HeadsetOffDetector).
    public var isHeadsetOff: Bool { offDetector.snapshot().isOff }

    /* How many of the four sensors are maxed out right now: touching nothing (see
     HeadsetOffDetector). 0 on a fitted head, whatever the face is doing; 3 or 4 as the
     headset comes off, a few seconds before isHeadsetOff. Judged every 2 seconds.
     Added 30 Sep 2026, additive. */
    public var maxedOutSensorCount: Int { offDetector.snapshot().maxed.filter { $0 }.count }

    /* How many sensors were at the ceiling through the whole of the last 2 seconds, not
     just for a moment. A hard clench can max a sensor out briefly; only a sensor touching
     nothing (or swamped by interference) stays pinned. Added 30 Sep 2026, additive. */
    public var pinnedSensorCount: Int { offDetector.pinnedCount() }

    /* Seconds since the headset last sent anything at all (counted from the moment of
     connection until the first data), or nil when it is not connected. A headset that has switched itself off or hung can stay
     "connected" for minutes before iOS gives up on it; this shows it within seconds.
     Added 30 Sep 2026, additive. */
    public var secondsSinceLastData: TimeInterval? {
        dataClockLock.lock(); defer { dataClockLock.unlock() }
        guard connected, lastDataUptime > 0 else { return nil }
        return ProcessInfo.processInfo.systemUptime - lastDataUptime
    }
    private let dataClockLock = NSLock()
    private var lastDataUptime: TimeInterval = 0
    private func setLastDataUptime(_ uptime: TimeInterval) {
        dataClockLock.lock(); lastDataUptime = uptime; dataClockLock.unlock()
    }
    
    
    //MARK: - Private
    //sensor data objects
    private var _eeg:MuseEEG
    private var _testEEG:MuseEEG
    private var _ppg:MusePPG
    private var _testPPG:MusePPG
    private var _accel:MuseAccel
    private var _accelRaw:[Int16] = []
    private var _batteryRaw:[UInt16] = []
    private let _mlManager: EEGMLManager
    private let _stateAnalyzer: EEGStateAnalyzer
    private var latestNoisePct: Double = 0.0
    private var latestCleanPct: Double = 0.0
    private var latestTensionPct: Double = 0.0
    private var latestBlinkPct: Double = 0.0
    private var latestPublishedQuietPct: Double = 0.0
    /* Per-frame blend weights at the ~21 Hz publish rate. The earlier 0.15/0.10 pair (~0.3-0.5 s)
     still let quiet swing fast enough to yank the music around — the wideband loudness it
     measures is naturally jumpy, and every jump went straight to the quiet-driven mixes. Slowed
     to fader-ride speed (Sep 2026): 0.03 falls in ~1.6 s, 0.02 rises in ~2.4 s — quiet now
     describes the last few seconds of stillness rather than the last few frames. Fall stays a
     touch quicker than rise so movement/tension still takes the quiet outputs down promptly.

     This is the SOURCE smoothing, ahead of the split to music and visuals, so it is the one place
     that fixes the shape of the signal for both. */
    private let quietFallSmoothing: Double = 0.03
    private let quietRecoverSmoothing: Double = 0.02

    // Diagnostic: how many brainwave-history points/sec this device's EEG pipeline publishes.
    // Athena vs legacy comparison for the chunky-vs-smooth chart investigation.
    private var _eegPublishCount: Int = 0
    private var _eegPublishWindowStart: Double = 0.0

    // Muse 2 PPG tolerates higher tension before gating heart metrics.
    // Muse S / Athena get a little more headroom because their PPG is stable under mild tension.
    private var heartTensionThreshold: Double {
        switch deviceName {
        case .muse2:
            return 99.0
        case .museS, .museAthena:
            return 90.0
        default:
            return 75.0
        }
    }

    //helper classes
    private let _parserLegacy:ParserLegacy = ParserLegacy() //processes 1/2/S data
    private let _parserAthena:ParserAthena = ParserAthena() //processes Athena data
    private var _fft:FFTManager = FFTManager()

    // Athena protocol diagnostics. These counters are observation-only: parsing still uses the
    // characteristic value read on processingQ so this test does not change existing behavior.
    private var _athenaRXSequence: UInt64 = 0
    private var _athenaLastRXUptime: TimeInterval = 0

    /* BACKLOG DETECTION, 19 Sep 2026.

     Notifications normally arrive at a steady ~100 a second. When the app has been paused
     (suspended in the background, frozen by the debugger, or stalled) and resumes, iOS hands
     over everything that queued up in one burst: seconds or minutes of samples in a few
     milliseconds. Analysed live, that burst replays the past at high speed through the state
     detectors, the music and the visualizer. The raw archive wants every sample; nothing
     else does.

     So the burst is measured here, on the callback thread, where arrival timing is real, and
     each notification carries a flag into the processing block saying whether to analyse it
     or only record it. Rate-based rather than time-based, because queued notifications all
     carry the same arrival time, so nothing about an individual packet gives it away.
     Main thread only. */
    private var recentCallbackUptimes: [TimeInterval] = []
    private let backlogWindow: TimeInterval = 0.25
    private let backlogThreshold = 90          //about 3.5x the normal ~26 per 250 ms
    private var backlogStartedUptime: TimeInterval = 0
    private var backlogDropped = 0
    ///Set at the top of each processing block and read by the Athena delegate callbacks,
    ///which run synchronously inside the parser on processingQ.
    private var isDiscardingBacklog = false

    /* LOAD GOVERNOR (13 Oct 2026). See ProcessingLoadGovernor. The wait every block measures
     (now minus when it was enqueued) is turned into a level: full, lean (epochs released less
     often) or catch-up (ingest only: every sample still reaches the raw archive, the off
     detector and the FFT window, but no epochs, no analysis, no publishes). A machine that
     keeps up never leaves full. Everything here is touched on processingQ except
     publishedLoadLevel, which the public getter reads under its lock. */
    private let governor = ProcessingLoadGovernor()
    ///Set at the top of each processing block from the governor's level and read by the
    ///delegate callbacks, like isDiscardingBacklog. Separate from the burst flag.
    private var isCatchingUp = false
    private var lastLoadLevel: ProcessingLoadGovernor.Level = .full
    private let loadLevelLock = NSLock()

    /* THE RAPID MIND READING (31 Dec 2026, additive: nothing else reads it, and no existing value changes).
     Jason, on a friend whose "mind runs rapid-fire fast beta and gamma": can the app tell such a mind from a
     calm one that is merely busy? The note density could not (both sat at its top). What did differ in the raw
     recordings is the TILT of the forehead spectrum: gamma (30 to 44 Hz) against low beta (13 to 20 Hz), in
     dB. A spectrum normally falls with frequency, so the tilt is negative: on 134 stored sessions of 29
     people its middle is -1.9 dB, and 17 of 28 people are over +1 dB for less than a tenth of a journey.
     In the friend's recording it sat at +1.2 dB, and four stored people are over +1 dB for half a journey or more.

       rapidMindTiltDb   the tilt, eased over rapidEaseSeconds, from the frontal pair (AF7 + AF8)
       rapidMind         the same as 0 to 1: 0 at rapidZeroDb (-1 dB), 1 at rapidFullDb (+3 dB), so 0.5 is +1 dB

     Both hold their last value while the forehead has no valid spectrum. KNOWN LIMITS: a forehead held tight
     for a whole session raises gamma too, and this cannot tell that from the brain; in the tensest tenth of
     moments the share over +1 dB doubles. It is published for listening tests and logs before anything is
     built on it. Readable from any thread. */
    public var rapidMind: Double {
        rapidLock.lock(); defer { rapidLock.unlock() }
        return min(max((rapidTilt - Self.rapidZeroDb) / (Self.rapidFullDb - Self.rapidZeroDb), 0), 1)
    }
    public var rapidMindTiltDb: Double {
        rapidLock.lock(); defer { rapidLock.unlock() }
        return rapidTilt
    }
    public static var rapidZeroDb: Double = -1
    public static var rapidFullDb: Double = 3
    public static var rapidEaseSeconds: Double = 3
    private let rapidLock = NSLock()
    private var rapidTilt: Double = -2 //the usual tilt, until the first reading
    private var rapidHasReading = false
    private var rapidLastUptime: TimeInterval = 0

    ///One frontal spectrum (linear power, bin n at n * SAMPLING_RATE / EEG_FFT_BINS Hz). On the processing queue.
    private func updateRapidMind(frontalSpectrum spectrum: [Double]) {
        let hzPerBin = XvMuseConstants.SAMPLING_RATE / Double(XvMuseConstants.EEG_FFT_BINS)
        guard hzPerBin > 0 else { return }
        func meanPower(_ lowHz: Double, _ highHz: Double) -> Double? {
            let from = Int((lowHz / hzPerBin).rounded(.up)), to = min(Int((highHz / hzPerBin).rounded(.up)), spectrum.count)
            guard to > from, from >= 0 else { return nil }
            var sum = 0.0
            for bin in from..<to { sum += spectrum[bin] }
            return sum / Double(to - from)
        }
        guard let lowBeta = meanPower(13, 20), let gamma = meanPower(30, 44), lowBeta > 0, gamma > 0 else { return }
        let tilt = 10 * log10(gamma / lowBeta)
        guard tilt.isFinite else { return }
        let now = ProcessInfo.processInfo.systemUptime
        rapidLock.lock()
        if rapidHasReading, now - rapidLastUptime < 2 {
            let step = 1 - exp(-(now - rapidLastUptime) / max(Self.rapidEaseSeconds, 0.01))
            rapidTilt += step * (tilt - rapidTilt)
        } else {
            rapidTilt = tilt //the first reading, or the first after a gap
            rapidHasReading = true
        }
        rapidLastUptime = now
        rapidLock.unlock()
    }
    private var publishedLoadLevel: Int = 0
    ///MUSE LOAD line: epochs released for sensor 3 (AF7) in the window.
    private var epochsForSensor3 = 0

    ///Headset on/off detection and its log. See HeadsetOffDetector.
    private let offDetector = HeadsetOffDetector()
    
    //grabs a timestamp when the system launches, to make timestamps easier to read
    private let _systemLaunchTime:Double = Date().timeIntervalSince1970
    
    private var deviceUUID:String?
    
    private let debug:Bool = true
    
    //matrix to store bytes from 4 sensors when recording test data
    private var eegSensorBytes: [[[UInt8]]] = Array(repeating: [], count: 4)
    private var ppgSensorBytes:[[UInt8]] = []
    public func printEEGPPGSensorBytes() {
        print("========== EEG/PPG Data Start ==========")
        for (sensorIndex, packets) in eegSensorBytes.enumerated() {
            print("EEG \(sensorIndex + 1):")
            print(packets)
            print("") // blank line between sensors
        }
        print("")
        print("PPG")
        print(ppgSensorBytes)
        print("========== EEG/PPG Data End ==========")
    }

    private static func museFrequencyBand(_ values: [Int], fallback: ClosedRange<Int>) -> ClosedRange<Int> {
        guard values.count >= 2 else { return fallback }
        let low = min(values[0], values[1])
        let high = max(values[0], values[1])
        return low...high
    }

    private static func museEEGConfig() -> XvEEGConfig {
        let baseConfig = XvSupportedDevices.museConfig
        let museBandConfig = baseConfig.withBandRanges((
            delta: museFrequencyBand(XvMuseConstants.FREQUENCY_BAND_DELTA, fallback: baseConfig.bandRanges.delta),
            theta: museFrequencyBand(XvMuseConstants.FREQUENCY_BAND_THETA, fallback: baseConfig.bandRanges.theta),
            alpha: museFrequencyBand(XvMuseConstants.FREQUENCY_BAND_ALPHA, fallback: baseConfig.bandRanges.alpha),
            beta: museFrequencyBand(XvMuseConstants.FREQUENCY_BAND_BETA, fallback: baseConfig.bandRanges.beta),
            gamma: museFrequencyBand(XvMuseConstants.FREQUENCY_BAND_GAMMA, fallback: baseConfig.bandRanges.gamma)
        ))

        return museBandConfig.withDetailBandRangeHz(
            XvMuseConstants.DETAIL_BANDPASS_LOW_HZ...XvMuseConstants.DETAIL_BANDPASS_HIGH_HZ
        )
    }
    
    
    //MARK: - INIT -
    //default range is 0 Hz delta to 45 Hz gamma
    ///startBluetoothImmediately: pass false to defer Bluetooth startup — creating
    ///the central manager is what triggers the iOS "Allow Bluetooth?" prompt, so
    ///apps that show onboarding first should wait; the prompt then appears on the
    ///first lookForNearbyMuses() call instead of at launch.
    public init(deviceUUID:String? = nil, startBluetoothImmediately: Bool = true) {

        if (deviceUUID == nil) {
            print("XvMuse: init with no deviceUUID")
        }
        
        //if a valid device ID string comes in, make a CBUUID for the bluetooth object
        var deviceCBUUID:CBUUID?
        
        if (deviceUUID != nil) {
            self.deviceUUID = deviceUUID //local storage
            deviceCBUUID = CBUUID(string: deviceUUID!)
        }
        
        eeg = XvmEEG(config: Self.museEEGConfig())
        
        _eeg = MuseEEG()
        _testEEG = MuseEEG()
        
        _ppg = MusePPG()
        _testPPG = MusePPG()
        _testPPG.reconcilesHRVClock = false //test data plays on a timer, not from a link (27 Dec 2026)
        
        _accel = MuseAccel()
        _mlManager = EEGMLManager()
        _stateAnalyzer = EEGStateAnalyzer()
        
     
        bluetooth = MuseBluetooth(deviceCBUUID: deviceCBUUID)
        bluetooth.delegate = self
        if startBluetoothImmediately {
            bluetooth.start()
        }
        
        _parserAthena.delegate = self
        _fft.delegate = self
        eeg.noteTriggers.delegate = self
        _mlManager.delegate = self
        _stateAnalyzer.delegate = self
    }
    
    //MARK: - Device API -
    //MARK: Nearby Muses
    public func lookForNearbyMuses(){

        //unconditional: this is the entry point for every scan, and a log that starts
        //here and then goes quiet is the signature of a scan that never began
        print("XvMuse: lookForNearbyMuses")

        //reset deviceID
        deviceUUID = nil
        bluetooth.reset()

        //connect bluetooth again. Starts Bluetooth first if it has not been started,
        //which is the case whenever the app deferred it with startBluetoothImmediately
        bluetooth.connect()
    }
    
    public func didFindNearby(muses: [CBPeripheral]) {
        //print("XvMuse: didFindNearby", muses)
        delegate?.didFindNearby(muses: muses)
    }

    public func didReceiveBluetoothState(_ bluetoothState: XvMuseBluetoothState, message: String) {
        delegate?.didReceiveBluetoothState(bluetoothState, message: message)
    }
    
    //MARK: User selects Muse
    
    public func userSelectedMuse(museDevice:CBPeripheral){
        
        if let museName = museDevice.name {
            
            // "Muse-66CD" -> "Muse"
            let parts = museName.split(separator: "-")
            if let firstPart = parts.first {
                majorVersion = String(firstPart)
            } else {
                // Fallback if no dash found
                majorVersion = museName
            }
            if (majorVersion == "Muse") {
                deviceName = .muse1
                applyQuietCalibration(deviceDefault: .legacy)
                applyStateCalibration(deviceDefaults: XvMuse.baseStateTuningDefaults)
                _ppg.set(deviceName: .muse1)
            } else if (majorVersion == "MuseS") {
                /* Both the Muse S and the Athena advertise as "MuseS" — same sleep-band housing.
                 This is the provisional guess; if the Athena main characteristic turns up during
                 discovery, discoveredAthena() overwrites both the device and the calibration. */
                deviceName = .museS
                applyQuietCalibration(deviceDefault: .museS)
                applyStateCalibration(deviceDefaults: XvMuse.museSStateTuningDefaults)
                _ppg.set(deviceName: .museS)
            }
            _stateAnalyzer.deviceLabel = deviceName?.rawValue ?? "?"
            print("XvMuse: Major version =", majorVersion ?? "unknown", "| Device may be", deviceName ?? .unknown)
        }
        
        bluetooth.stop() //stop the search
        bluetooth.load(muse: museDevice) //load user selected muse
        processingQ.asyncAfter(deadline: .now() + 1) {
            self.bluetooth.connect()
        }
    }
    
    //MARK: Discovered sensors
    func discoveredPPG() {
        if (majorVersion == "Muse"){
            minorVersion = "2"
            deviceName = .muse2
            applyQuietCalibration(deviceDefault: .muse2)
            applyStateCalibration(deviceDefaults: XvMuse.baseStateTuningDefaults)
            _ppg.set(deviceName: .muse2)
            _stateAnalyzer.deviceLabel = XvDeviceName.muse2.rawValue
        }
        print("XvMuse: Version:", majorVersion ?? "unknown", minorVersion ?? "unknown", "| Device", deviceName ?? .unknown)
    }
    func discoveredAthena() {
        minorVersion = "Athena"
        deviceName = .museAthena
        applyQuietCalibration(deviceDefault: .athena)
        applyStateCalibration(deviceDefaults: XvMuse.athenaStateTuningDefaults)
        _ppg.set(deviceName: .museAthena)
        _stateAnalyzer.deviceLabel = XvDeviceName.museAthena.rawValue
        print("XvMuse: Version:", majorVersion ?? "unknown", minorVersion ?? "unknown", "| Device", deviceName ?? .unknown)
    }
    
    //MARK: Start streaming
    public func startMuse(){
        print("XvMuse: Start streaming Muse data")
        //the reset lands on the processing queue ahead of the first data block, so the
        //buffer progress flags are only ever touched there (13 Oct 2026)
        processingQ.async { [weak self] in self?._fft.resetBufferProgress() }
        bluetooth.startStreaming()
    }

    //MARK: - Processing load API (13 Oct 2026, additive)

    /* Epoch gate: time (the default, as always) or a sample count. Applied on the processing
     queue. Odyssey uses .samples(XvMuseConstants.EPOCH_REFRESH_SAMPLES). */
    public func setEpochGate(_ gate: XvMuseEpochGate) {
        processingQ.async { [weak self] in
            guard let self else { return }
            switch gate {
            case .time(let seconds): self._fft.epochGate = .time(seconds)
            case .samples(let count): self._fft.epochGate = .samples(count)
            }
        }
    }

    ///Set false to keep the pipeline at full on every block, whatever the queue wait.
    public static var isProcessingLoadGovernorEnabled: Bool = true

    /* Set true to take each EEG epoch's resting offset out before its FFT (30 Dec 2026, additive; false by
     default, which leaves every spectrum as it has always been). See FFT.removesRestingOffset for why:
     the offset read as false alpha on guests whose signal wanders. Applies to every sensor, live and
     test sets alike. Set once, before streaming starts. */
    public static var removesEEGRestingOffset: Bool {
        get { FFT.removesRestingOffset }
        set { FFT.removesRestingOffset = newValue }
    }

    ///0 full, 1 lean x2, 2 lean x4, 3 catch-up. Readable from any thread.
    public var processingLoadLevel: Int {
        loadLevelLock.lock(); defer { loadLevelLock.unlock() }
        return publishedLoadLevel
    }

    ///How many accepted respiration samples pass between breath-rate recomputes. 1 (the
    ///default) recomputes on every sample, as before. Applied on the processing queue.
    public func setRespirationRecomputeEverySamples(_ n: Int) {
        processingQ.async { [weak self] in
            guard let self else { return }
            self._ppg.setRespirationRecomputeEverySamples(n)
            self._testPPG.setRespirationRecomputeEverySamples(n)
        }
    }

    ///Once per block, before any work: the governor turns the block's queue wait into a level,
    ///the level sets the epoch gate and the catch-up flag, and a change is logged and published.
    private func applyProcessingLoad(queueWait: Double, now: Double) {
        let level: ProcessingLoadGovernor.Level = Self.isProcessingLoadGovernorEnabled
            ? governor.observe(queueWait: queueWait, now: now)
            : .full
        isCatchingUp = (level == .catchUp)
        _fft.epochGateMultiplier = level.epochGateMultiplier
        guard level != lastLoadLevel else { return }
        if Self.logProcessingLoad { //quiet unless the load log is on (14 Oct 2026); the delegate still hears every change
            print(String(format: "MUSE LOAD LEVEL | %@ -> %@ (queue wait %.2f s)", lastLoadLevel.name, level.name, queueWait))
        }
        lastLoadLevel = level
        loadLevelLock.lock(); publishedLoadLevel = level.code; loadLevelLock.unlock()
        delegate?.didChangeProcessingLoadLevel(level.code, queueWaitSeconds: queueWait)
    }

    ///Connect, disconnect, test data start or stop. On processingQ.
    private func resetProcessingLoad() {
        let now = ProcessInfo.processInfo.systemUptime
        governor.reset(now: now)
        applyProcessingLoad(queueWait: 0, now: now)
    }

    ///The FFT path for one packet. Counts AF7 (sensor 3) epochs for the MUSE LOAD line.
    private func processFFT(_ packet: MuseEEGPacket, allowEpoch: Bool) -> FFTResultSet? {
        let result = _fft.process(eegPacket: packet, allowEpoch: allowEpoch)
        if Self.logProcessingLoad, packet.sensor == 3, result != nil { epochsForSensor3 += 1 }
        return result
    }
    
    
    
    //MARK: - DATA PROCESSING -
    internal func parse(bluetoothCharacteristic: CBCharacteristic) {

        let callbackUUID = bluetoothCharacteristic.uuid
        let callbackUptime = ProcessInfo.processInfo.systemUptime
        setLastDataUptime(callbackUptime) //see secondsSinceLastData

        /* ARRIVAL TIME (13 Oct 2026). The packet timestamp used to be taken inside the processing
         block, so whenever the queue was behind it was processing time, late by the queue wait.
         Taken here, on the delivery thread, it is when the notification arrived. The packets,
         the FFT window and the raw archive all carry it. Smaller number: launch time is removed. */
        let arrivalTimestamp:Double = Date().timeIntervalSince1970 - _systemLaunchTime
        /* The same moment on a clock that cannot be set and keeps counting through sleep (27 Dec
         2026). The HRV engine finds lost samples by counting against it (MusePPG.feedHRVEngine);
         the wall clock above would read as a hole, or hide one, if it were set during a session. */
        let arrivalUptime:Double = Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1_000_000_000.0

        /* The value MUST be copied here, synchronously, inside the Bluetooth callback.

         CoreBluetooth reuses one CBCharacteristic object per characteristic and overwrites
         its .value with every notification. This used to be read inside the processingQ
         block below, i.e. later, by which time a newer notification may already have
         replaced it. Whenever two notifications landed before the queue caught up, the
         first one's data was lost and the second one's was parsed twice.

         Found 18 Sep 2026 in a raw archive minute: ~95 packets per minute duplicated
         exactly, in EEG and optics alike, each one paired with a silent loss. The counts
         still looked healthy (the duplicates filled in for the losses), which is how it
         went unnoticed, but every duplicate spliced a repeated 16 ms of EEG into the
         stream and stretched a heartbeat interval by 47 ms. It got worse whenever
         delivery turned bursty. */
        let characteristicValue = bluetoothCharacteristic.value

        //backlog check: is this notification part of a burst? (see the declaration)
        recentCallbackUptimes.append(callbackUptime)
        recentCallbackUptimes.removeAll { callbackUptime - $0 > backlogWindow }
        let isBacklog = recentCallbackUptimes.count > backlogThreshold
        if isBacklog {
            if backlogStartedUptime == 0 {
                backlogStartedUptime = callbackUptime
                print("XvMuse: delivery burst, \(recentCallbackUptimes.count) notifications in 250 ms (normal about 26). Live analysis paused; the raw archive keeps them")
            }
            backlogDropped += 1
        } else if backlogStartedUptime > 0 {
            print(String(format: "XvMuse: delivery burst over after %.1fs, %d notifications kept out of live analysis",
                         callbackUptime - backlogStartedUptime, backlogDropped))
            backlogStartedUptime = 0
            backlogDropped = 0
        }

        var athenaRXSequence: UInt64 = 0
        var athenaIngressDeltaMS: Double = 0
        if callbackUUID == XvMuseConstants.CHAR_ATHENA_MAIN {
            _athenaRXSequence &+= 1
            athenaRXSequence = _athenaRXSequence

            if _athenaLastRXUptime > 0 {
                athenaIngressDeltaMS = (callbackUptime - _athenaLastRXUptime) * 1_000.0
            }
            _athenaLastRXUptime = callbackUptime
        }
        
        let enqueuedAt = ProcessInfo.processInfo.systemUptime //MUSE LOAD: the wait in the queue (13 Oct 2026)
        processingQ.async { [weak self] in

            //safety checks
            guard let self = self else { return }
            //the copy taken in the callback, never bluetoothCharacteristic.value (see above)
            guard let _data:Data = characteristicValue else { return }
            let queueWait = ProcessInfo.processInfo.systemUptime - enqueuedAt
            self.noteQueueWait(queueWait)
            /* NAMED FOR THE PROFILER (Odyssey, 13 Oct 2026, additive): dispatch threads carry no
             name, so this work showed as an unnamed thread at 75% of a core on the iPad 6. The
             thread is named each time it picks up a block (cheap), and the time spent in each
             block is summed and printed every two seconds (XvMuse.logProcessingLoad). */
            pthread_setname_np("xvmuse processing")
            let blockStart = ProcessInfo.processInfo.systemUptime
            defer { self.noteProcessingTime(since: blockStart) }
            //the governor sees every block, logging on or off (13 Oct 2026)
            self.applyProcessingLoad(queueWait: queueWait, now: blockStart)

            /* Mock data yields to the real thing. Test packets never come through here — they are
             injected straight into processAndPublishEEGData — so any characteristic arriving in
             this parser is proof of a live, connected headset. If a test set is still looping at
             that moment, the two sources would interleave into one stream and every downstream
             number would be a blend of recorded and live data. (This actually happened during a
             quiet-calibration recording: the log was half test set, half headset.) */
            /* THE HEADSET, MUTED (Odyssey, 30 Dec 2026, additive): while liveDataMuted is true the headset
             stays connected and its packets stop here, unread, so a test set can play in its place and
             is not stopped by them. Set it back to false and the headset is heard again. */
            if self.liveDataMuted { return }
            if self.isTestDataRunning {
                print("XvMuse: Live device data arrived — stopping test data set", self.testDataSet)
                //flag drops here so this fires once; the timers themselves must be invalidated
                //on the main thread, where they were scheduled
                self.isTestDataRunning = false
                DispatchQueue.main.async { self.stopTestData() }
            }
            
            //the notification's arrival time, captured on the delivery thread (see arrivalTimestamp)
            let timestamp:Double = arrivalTimestamp
            self._ppg.packetArrivalUptime = arrivalUptime //for the HRV engine's sample count (see arrivalUptime)
            
            //the Athena delegate callbacks run synchronously inside the parser, so this
            //flag is how they learn whether to analyse this notification or only record it
            self.isDiscardingBacklog = isBacklog
            //legacy path: analyse this notification's EEG, or only ingest it (burst or catch-up)
            let analyse = !isBacklog && !self.isCatchingUp

            //MARK: route Athena data to parser
            // Special-case Athena main stream BEFORE legacy parsing
            if bluetoothCharacteristic.uuid == XvMuseConstants.CHAR_ATHENA_MAIN {
                let bytes = [UInt8](_data)
                timed("parse") {
                    self._parserAthena.parse(
                        bytes: bytes,
                        timestamp: timestamp,
                        rxSequence: athenaRXSequence,
                        ingressDeltaMS: athenaIngressDeltaMS
                    )
                }
                //results are returned by delegate callbacks below
                return
            }
        
            //MARK: Legacy processing (Muse 1/2/S)
            var bytes:[UInt8] = [UInt8](_data) //move into an array
            
            let packetIndex:UInt16 = _parserLegacy.getPacketIndex(fromBytes: bytes) //remove and store package index
            bytes.removeFirst(2) //2 bytes is 1 UInt16 package index

            
            
            // local func to make EEG packet from the above variables
            
            func _makeEEGPacket(i:Int) -> MuseEEGPacket {
                
                //uncomment to store bytes for test data recording
                //and wire a key P command to fire off printEEGPPGSensorBytes() at the end
                //eegSensorBytes[i].append(bytes)
                
                //to see a single packet for testing
                //if (i == 2) { print(bytes, ",") }
                
                let samples = _parserLegacy.getEEGSamples(from: bytes)
                tickRate("rawEEG", samples: samples.count, bytes: samples.count * 4)
                countRawEEGSamples(samples.count, packetSensorIndex: i)
                if let index = configSensorIndex(fromPacketIndex: i) { offDetector.addEEG(configSensorIndex: index, samples: samples) }
                if let observer = rawDataObserver, let index = configSensorIndex(fromPacketIndex: i) {
                    observer.didReceiveRawEEG(
                        configSensorIndex: index,
                        samples: samples,
                        deviceTime: timestamp
                    )
                }
                return MuseEEGPacket(
                    packetIndex: packetIndex,
                    sensor: i,
                    timestamp: timestamp,
                    samples: samples)
            }
            
            // local func to make PPG packet from the above variables
            
            func _makePPGPacket(sensor: Int) -> MusePPGPacket {
                
                //uncomment to store bytes for test data recording
                //and wire a key P command to fire off printEEGPPGSensorBytes() at the end
                //ppgSensorBytes.append(bytes)
                
                //print off a single packet for testing
                //print(bytes, ",")
                
                let samples = _parserLegacy.getPPGSamples(from: bytes)
                tickRate("rawPPG", samples: samples.count, bytes: samples.count * 4)
                countRawPPGSamples(samples.count)
                if sensor == 1 { offDetector.addPPG(samples: samples) }
                rawDataObserver?.didReceiveRawPPG(
                    channelIndex: sensor,
                    samples: samples,
                    deviceTime: timestamp
                )
                return MusePPGPacket(
                    packetIndex: packetIndex,
                    sensor: sensor,
                    timestamp: timestamp,
                    samples: samples)
            }
    
            //check the char ID and parse data based on it
           
            switch bluetoothCharacteristic.uuid {
                
            
                /*
                uint:12,uint:12,uint:12,uint:12,
                uint:12,uint:12,uint:12,uint:12,
                uint:12,uint:12,uint:12,uint:12"
                UInt12 x 12 time samples
                eeg order: tp10 af8 tp9 af7
                */
                
                //MARK: EEG
                //parse the incoming data through the parser, which includes FFT. Returned value is an FFTResult, which updates the MuseEEG object
            //packet order
            //0 TP10: right ear
            //1 AF08: right forehead
            //2 TP09: left ear
            //3 AF07: left forehead
            //_makeEEGPacket also feeds the raw archive, so it always runs, and the samples always
            //go into the FFT window so it stays contiguous; epochs and the publish are skipped
            //while a backlog burst is being delivered or a backlog is being worked off
            case XvMuseConstants.CHAR_TP10:
                 let packet = _makeEEGPacket(i: 0)
                 _eeg.update(withFFTResultSet: processFFT(packet, allowEpoch: analyse))
            case XvMuseConstants.CHAR_AF8:
                 let packet = _makeEEGPacket(i: 1)
                 _eeg.update(withFFTResultSet: processFFT(packet, allowEpoch: analyse))
            case XvMuseConstants.CHAR_TP9:
                 let packet = _makeEEGPacket(i: 2)
                 _eeg.update(withFFTResultSet: processFFT(packet, allowEpoch: analyse))
            case XvMuseConstants.CHAR_AF7:
                 let packet = _makeEEGPacket(i: 3)
                 _eeg.update(withFFTResultSet: processFFT(packet, allowEpoch: analyse))
                 
                 //only broadcast the MuseEEG object once per cycle, giving each sensor the chance to input its new sensor data
                 if analyse { processAndPublishEEGData(from: convert(museEEG: _eeg)) }
                
                //MARK: PPG
            case XvMuseConstants.CHAR_PPG1, XvMuseConstants.CHAR_PPG2, XvMuseConstants.CHAR_PPG3:

                //PPG1 values ~ 87,000
                //PPG2 values ~ 280,000
                //PPG3 values ~ 0-100 but very erratic
                //Athena PPG averaged values ~7
                //PPG2 is what I usually use for Muse S
                //PPG3 works on Muse 2 as well
                //all PPGs now work on Muse S if preset is set to 51 on init

                /*
                 //https://mind-monitor.com/forums/viewtopic.php?f=19&t=1379
                 //https://developer.apple.com/documentation/accelerate/signal_extraction_from_noise
                uint:24,uint:24,uint:24
                uint:24,uint:24,uint:24
                UInt24 x 6 samples
                */

                //print(bytes) // <-- use to print out test PPG samples

                let ppgSensorIndex: Int
                switch bluetoothCharacteristic.uuid {
                case XvMuseConstants.CHAR_PPG1:
                    ppgSensorIndex = 0
                case XvMuseConstants.CHAR_PPG2:
                    ppgSensorIndex = 1
                case XvMuseConstants.CHAR_PPG3:
                    ppgSensorIndex = 2
                default:
                    ppgSensorIndex = 1
                }

                //_makePPGPacket feeds the raw archive, so it always runs
                let ppgPacket = _makePPGPacket(sensor: ppgSensorIndex)
                //catch-up (13 Oct 2026): beats are still detected from every sample and heart
                //events still go out; the waveform arrays are neither built nor delivered
                let buildPPGStreams = !self.isCatchingUp
                if isBacklog { _ppg.noteDiscarded(ppgPacket: ppgPacket) } //the HRV engine counts the hole and times no beat across it (27 Dec 2026)
                defer { deliverNewHRVReading(from: _ppg) } //every 5 s of signal, heart events or none (27 Dec 2026)
                if !isBacklog, let ppgResult:MusePPGResult = _ppg.update(
                    withPPGPacket: ppgPacket,
                    allowsHeartMetrics: heartGateNoisePct <= 35.0 && latestTensionPct < heartTensionThreshold,
                    allowsRespMetrics: heartGateNoisePct <= 35.0,
                    buildStreams: buildPPGStreams
                ) {

                    //if streams are valid...
                    if buildPPGStreams, let ppgStreams:MusePPGStreams = ppgResult.streams {

                        //send blood flow and resp streams to parent
                        tickRate("PPG", bytes: (ppgStreams.bloodFlow.count + ppgStreams.resp.count) * 4)
                        delegate?.didReceive(ppgStreams: convert(musePPGStreams: ppgStreams))
                    }
                    
                    //if heart event is valid...
                    if let ppgHeartEvent:MusePPGHeartEvent = ppgResult.heartEvent {
                        //send up to parent
                        //print("XvMuse: didReceive heart event", ppgHeartEvent.bpm, ppgHeartEvent.sdnn, ppgHeartEvent.pulseStrength)
                        tickRate("HEART", bytes: 16) //bpm, strength, sdnn, hrvBaseline as Float32
                        offDetector.noteHeartbeat()
                        delegate?.didReceive(ppgHeartEvent: convert(musePPGHeartEvent: ppgHeartEvent))
                    }
                }
                
            case XvMuseConstants.CHAR_ACCEL:
                
                //MARK: Accel
                /*
                 pattern = "int:16,int:16,int:16,int:16,int:16,int:16,int:16,int:16,int:16"
                 Int16 9 xyz samples (x,y,z,x,y,z,x,y,z)
                */
                
                _accelRaw = Bytes.constructInt16Array(fromUInt8Array: bytes, packetTotal: 9)
                tickRate("rawACCEL", samples: 3, bytes: 9 * 4) //3 xyz samples (9 values) per packet
                countRawIMUSamples(3)
                offDetector.addAccel(x: _parserLegacy.getXYZ(values: _accelRaw, start: 0),
                                   y: _parserLegacy.getXYZ(values: _accelRaw, start: 1),
                                   z: _parserLegacy.getXYZ(values: _accelRaw, start: 2))
                if let observer = rawDataObserver {
                    observer.didReceiveRawIMU(
                        x: _parserLegacy.getXYZ(values: _accelRaw, start: 0),
                        y: _parserLegacy.getXYZ(values: _accelRaw, start: 1),
                        z: _parserLegacy.getXYZ(values: _accelRaw, start: 2),
                        deviceTime: timestamp
                    )
                }

                //skipped during a burst. In catch-up (13 Oct 2026) the movement value is still kept
                //current, for the HRV engine, which takes every PPG sample then (27 Dec 2026); only
                //the publishing waits
                if !isBacklog {
                    let museAccel = _accel.update(
                        withAccelPacket: MuseAccelPacket(
                            x: _parserLegacy.getXYZ(values: _accelRaw, start: 0),
                            y: _parserLegacy.getXYZ(values: _accelRaw, start: 1),
                            z: _parserLegacy.getXYZ(values: _accelRaw, start: 2)
                        )
                    )
                    _ppg.addMovement(museAccel.movement)
                    if !self.isCatchingUp {
                        let _accelPacket:XvAccelPacket = convert(museAccelPacket: museAccel)
                        tickRate("ACCEL", bytes: 16) //x, y, z, movement as Float32
                        delegate?.didReceive(accelPacket: _accelPacket)
                    }
                }
                
                
            case XvMuseConstants.CHAR_BATTERY:
                
                //MARK: Battery
                /*
                 pattern = "uint:16,uint:16,uint:16,uint:16"
                 UInt16 battery / 512
                 UInt16 fuel gauge * 2.2
                 UInt16 adc volt
                 UInt16 temperature
                 //the rest is padding
                */
                
                _batteryRaw = Bytes.constructUInt16Array(fromUInt8Array: bytes, packetTotal: 4)
                guard _batteryRaw.count >= 4 else { //a short packet: nothing to read (1 Jan 2027; this crashed on the index before)
                    if Self.logBattery { print("MUSE BATTERY | battery packet too short:", [UInt8](_data).map { String(format: "%02x", $0) }.joined(separator: " ")) }
                    return
                }
                
                //parse the percentage and send up to parent
                let primaryBatteryPercent = Int16(_batteryRaw[0] / XvMuseConstants.BATTERY_PCT_DIVIDEND)
                let ignored = shouldIgnorePrimaryBattery(primaryBatteryPercent)
                if Self.logBattery, Date().timeIntervalSince(_batteryLogTime) >= 10 {
                    _batteryLogTime = Date()
                    print(String(format: "MUSE BATTERY | battery packet, whole: %@ | four numbers after the counter: %d %d %d %d | read as %d%% | %@",
                                 [UInt8](_data).map { String(format: "%02x", $0) }.joined(separator: " "),
                                 Int(_batteryRaw[0]), Int(_batteryRaw[1]), Int(_batteryRaw[2]), Int(_batteryRaw[3]), Int(primaryBatteryPercent),
                                 ignored ? "not sent on: a zero is not a reading" : "sent to the app"))
                }
                guard !ignored else { return }
                delegate?.didReceive(batteryPacket:
                    XvBatteryPacket(
                        percentage: primaryBatteryPercent
                    )
                )

            case XvMuseConstants.CHAR_CONTROL:
                
                //MARK: Control Commands
                //any calls to the headband cause a reply. With most its a "rc:0" response code = 0 (success)
                //getting device info or a control status send back JSON dictionaries with several vars
                //note: this package does not use packetIndex, so pass in the raw charactersitic value.
                //The copy taken in the callback, not bluetoothCharacteristic.value: a status reply
                //arrives as many notifications in a row, and reading late spliced fragments of the
                //wrong ones together, which is where replies like "sn": "7010-PEVF-FC29-fc-2f" came from
                if let commandResponse: [String: Any] = _parserLegacy.parse(controlLine: _data) {
                    
                    // Drop the rc field
                    var filtered = commandResponse
                    filtered.removeValue(forKey: "rc")
                    
                    // If nothing is left (i.e. it was just ["rc": 0]), ignore it
                    guard !filtered.isEmpty else {
                        return
                    }
                    
                    // Otherwise, broadcast the response
                    //print("XvMuse: commandResponse:", filtered) //muted 21 Sep 2026
                    delegate?.didReceive(commandResponse: filtered)

                    /* Battery now comes from here on Athena firmware 3.1.29.

                     The old path was subpacket tag 0x98, which that firmware stopped sending —
                     it appears zero times across thousands of packets. The readings that used to
                     arrive on it were never real anyway: they came from a misaligned tag scan
                     finding the byte 0x98 inside raw sensor data, which is why they reported
                     139%, 178% and 255%.

                     "bp" in the control response is a genuine percentage, arrives on its own
                     schedule, and needs no reverse engineering. */
                    if Self.logBattery, filtered["bp"] != nil || filtered["fw"] != nil || filtered["hw"] != nil {
                        //the status reply without the serial number and the radio address
                        let shown = filtered.filter { !["sn", "ma", "id", "hn"].contains($0.key) }
                        print("MUSE BATTERY | status reply:", shown.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " "))
                    }
                    if let bp = batteryPercentage(fromCommandResponse: filtered) {
                        didPublishCommandResponseBatteryPacket(bp)
                        delegate?.didReceive(batteryPacket: XvBatteryPacket(percentage: bp))
                    }
                }
                
            default:
                //print("Unused UUID:", bluetoothCharacteristic.uuid)
                break
            }
            
        }
    }

    private static func athenaDiagnosticHex(_ data: Data, limit: Int) -> String {
        data.prefix(limit).map { String(format: "%02X", Int($0)) }.joined()
    }

    private static func athenaDiagnosticChecksum(_ data: Data) -> String {
        // FNV-1a is only a compact log fingerprint; it is not used for validation or parsing.
        var hash: UInt32 = 2_166_136_261
        for byte in data {
            hash ^= UInt32(byte)
            hash &*= 16_777_619
        }
        return String(format: "%08X", hash)
    }
    
    private func processAndPublishEEGData(from eegPacket: XvEEGPacket) {

        // === EEG publish-rate diagnostic === (history points/sec → chart smoothness)
        let now = Date().timeIntervalSince1970
        if _eegPublishWindowStart == 0.0 { _eegPublishWindowStart = now }
        _eegPublishCount += 1
        if now - _eegPublishWindowStart >= 1.0 {
            // print(String(format: "EEG RATE | %@ | %d publishes/sec", "\(deviceName ?? .unknown)", _eegPublishCount))
            _eegPublishCount = 0
            _eegPublishWindowStart = now
        }

        let publishStart = ProcessInfo.processInfo.systemUptime
        let publishInnerBefore = (stageSeconds["eeg analysis"] ?? 0) + (stageSeconds["ml"] ?? 0) + (stageSeconds["state"] ?? 0)
        defer { //what is left of the publish once the analysis, ML and state are taken out is the app's delegate work
            if Self.logProcessingLoad {
                let total = ProcessInfo.processInfo.systemUptime - publishStart
                let inner = (stageSeconds["eeg analysis"] ?? 0) + (stageSeconds["ml"] ?? 0) + (stageSeconds["state"] ?? 0)
                    - (publishInnerBefore)
                stageSeconds["app delegates", default: 0] += max(0, total - inner)
            }
        }
        timed("eeg analysis") { eeg.process(eegPacket: eegPacket) }
        delegate?.didReceiveEEGPosition(
            deltaPan: eeg.position.panDelta,
            thetaPan: eeg.position.panTheta,
            alphaPan: eeg.position.panAlpha,
            betaPan: eeg.position.panBeta,
            gammaPan: eeg.position.panGamma,
            deltaX: eeg.position.delta.x,
            deltaY: eeg.position.delta.y,
            thetaX: eeg.position.theta.x,
            thetaY: eeg.position.theta.y,
            alphaX: eeg.position.alpha.x,
            alphaY: eeg.position.alpha.y,
            betaX: eeg.position.beta.x,
            betaY: eeg.position.beta.y,
            gammaX: eeg.position.gamma.x,
            gammaY: eeg.position.gamma.y
        )

        tickRate("PSD", bytes: (eeg.linearSpectrum.count + eeg.detailLinearSpectrum.count) * 4)
        delegate?.didReceive(linearSpectrum: eeg.linearSpectrum)
        delegate?.didReceive(detailLinearSpectrum: eeg.detailLinearSpectrum)
        /* ML HEARTBEAT — must never be starved by the adaptive weights. The device average
         goes EMPTY when every pad is fully distrusted (all contact weights 0 — the ordinary
         headset-on-the-table case), and this call's callback is the sole writer of the
         per-sensor scores that could ever recover those weights. Feeding it the weighted
         average therefore created a permanent lockout: weights 0 -> empty average -> ML
         guard bails -> no callback -> weights stay 0 forever, surviving a re-seated headset.
         When the weighted average is empty, drive the cadence with any valid sensor's
         spectrum instead — the callback ignores the device-level score and judges each
         sensor individually, so the input only needs to exist, not be meaningful. */
        let mlDriveSpectrum = !eeg.linearSpectrum.isEmpty
            ? eeg.linearSpectrum
            : (eeg.sensors.first(where: { $0.hasValidSpectrum })?.linearSpectrum ?? [])
        timed("ml") { _mlManager.process(linearSpectrum: mlDriveSpectrum) }

        /* Signal quality is emitted from here rather than from the ML callback, because only one
         of its three parts comes from the model. Noise is the BEST enabled sensor's held score
         (adaptive weighting — only high when every pad is compromised); tension and blink are
         measured straight off the spectrum by XvEEGAnalysis, each against its own drifting
         resting level. Publishing all of it on the EEG cadence keeps the three in step.

         Tension and blink do NOT read the contact-weighted average (since 21 Sep 2026): a
         moving face is what makes every pad look noisy, so that average faded out exactly
         when tension was strongest and the scores froze. They read every sensor, with a
         floor on the weight so one genuinely loose pad is still outvoted. See
         XvmEEG.updateTensionFeed. A headset judged OFF the head scores zero. */
        latestTensionPct = eeg.analysis.tension
        latestBlinkPct = eeg.analysis.blink

        timed("state") {
            _stateAnalyzer.updateSignalQuality(
                clean: latestCleanPct,
                tension: latestTensionPct,
                blink: latestBlinkPct
            )
        }

        delegate?.didReceiveML(
            noise: latestNoisePct,
            tension: latestTensionPct,
            blink: latestBlinkPct,
            clean: latestCleanPct
        )

        /* THE FRONTAL SPECTRUM: AF7 + AF8 only, averaged in parallel with the four-sensor
         broadband. Per Penijean — EEG in the front, EMG in the back. The temporals sit over jaw
         and neck muscle and are assumed to be contaminated for most wearers, so anything measuring
         brain state reads from the forehead pair while the artifact detectors keep the broadband.

         `eeg.front` is a plain cached lookup — XvEEG invalidates region caches once per packet in
         process(), so repeated reads within this cycle all hit the cache. The local is just for
         readability. */
        let frontal = eeg.front
        let frontalSpectrum = frontal.linearSpectrum

        /* The region drops sensors that have no valid spectrum, so if BOTH forehead pads are out
         it hands back an empty array — and an empty spectrum reads as theta 0 / quiet 0, which is
         a plausible-looking number rather than an obvious failure. Freezing the state values is
         the honest response: there is no frontal EEG this frame, and the onboarding screens that
         show these states already hide themselves on forehead noise.

         Everything derived from the broadband — signal quality, tension, blink, the brainwave
         history — is published above and below regardless, since it is unaffected. */
        if !frontalSpectrum.isEmpty {
            updateRapidMind(frontalSpectrum: frontalSpectrum) //31 Dec 2026, additive: see THE RAPID MIND READING
            delegate?.didReceive(frontLinearSpectrum: frontalSpectrum)

            //Quiet: absolute low activity across the bandwidth, now frontal-only
            //(the "state" stage now also times the analyzer's band and spectrum work, gatedQuiet
            //and the gamma focus smoothing, so "app delegates" reports the app alone, 13 Oct 2026)
            let rawQuiet = frontal.analysis.quiet
            let quiet = timed("state") { gatedQuiet(fromRawQuiet: rawQuiet, levelDb: frontal.analysis.quietLevelDb) }
            delegate?.didReceiveQuiet(quiet)

            /* Focus and meditation are measured from the clean detail-window shape. Alpha/beta use
             the detail-window bands, which are already forehead-only (DETAIL_EEG_SENSOR_IDS). Theta
             and quiet now come from the frontal region for the same reason; delta and gamma stay
             broadband because they serve as artifact context rather than as states themselves. */
            timed("state") {
                _stateAnalyzer.updateBands(
                    delta: eeg.delta.decibel,
                    theta: frontal.theta.decibel,
                    alpha: eeg.detailAlpha.decibel,
                    beta: eeg.detailBeta.decibel,
                    gamma: eeg.gamma.decibel,
                    //raw, not gated — the gated value already carries tension damping, which dreamy
                    //applies separately, and double-counting it would suppress dreamy twice over
                    quiet: frontal.analysis.quiet,
                    quietDb: frontal.analysis.quietLevelDb
                )
            }

            /* Ear pair (TP9+TP10) — now feeds meditation's alpha gate, routed by ear
             confidence (see EEGStateAnalyzer.updateEarBands). The level gap between the ear and
             forehead pairs is the contact-quality evidence: hair over an ear pad reads far
             hotter or far deader than the forehead ever does. When the sides region hands back
             no spectrum (ear sensors off in the UI, or both pads invalid), confidence collapses
             and the gate falls back to the forehead pair automatically. */
            let sides = eeg.sides
            if !sides.linearSpectrum.isEmpty {
                /* Ear trust uses the SAME per-sensor noise scores that drive the weights and
                 the interface's sensor symbols — one noise system, one opinion, everywhere
                 (now read from the held per-sensor values instead of re-running the model
                 here). Each valid ear judged separately and the worse one rules: even with
                 contact-weighted averaging, a partially-degraded pad still colors the sides
                 spectrum the alpha is measured from. An ear disabled in the UI isn't judged. */
                /* Only ears still CONTRIBUTING to the sides average get a vote: on the
                 25-60 partial ramp a degraded pad both colors the average and lowers trust
                 (consistent), but at >=60 it contributes nothing — letting it keep vetoing
                 would defeat the whole "one clean ear keeps meditation alive" behavior. */
                var earNoises: [Double] = []
                if eeg.TP9.hasValidSpectrum && heldSensorNoise[0] < sensorWeightNoiseFull {
                    earNoises.append(heldSensorNoise[0])
                }
                if eeg.TP10.hasValidSpectrum && heldSensorNoise[3] < sensorWeightNoiseFull {
                    earNoises.append(heldSensorNoise[3])
                }
                timed("state") {
                    _stateAnalyzer.updateEarBands(
                        delta: sides.delta.decibel,
                        theta: sides.theta.decibel,
                        alpha: sides.alpha.decibel,
                        beta: sides.beta.decibel,
                        gamma: sides.gamma.decibel,
                        noisePct: earNoises.max() ?? 100.0
                    )
                }
            } else {
                timed("state") { _stateAnalyzer.earBandsUnavailable() }
            }

            /* Theta PROMINENCE has to read the same spectrum theta's amplitude came from, or dreamy
             would score its size from the forehead and its shape from the whole head. */
            timed("state") { _stateAnalyzer.processFrontalSpectrum(frontalSpectrum) }
        }

        //the dominant-rhythm tracker stays on the broadband, where it was tuned.
        //MUSE LOAD note: processDetailSpectrum is also where the analyzer publishes its state,
        //dimensions and tuning readout (about four times a second), so the app's handlers for
        //those three calls are counted under "state", not "app delegates" (13 Oct 2026)
        timed("state") {
            _stateAnalyzer.processFullSpectrum(eeg.linearSpectrum)
            _stateAnalyzer.processDetailSpectrum(eeg.detailLinearSpectrum)
        }

        //the smoothing is "state" work; the delegate call stays outside the stage so
        //"app delegates" reports the app alone (13 Oct 2026)
        let gammaFocus: Double? = timed("state") { updateGammaFocus(gammaDb: eeg.gamma.decibel) }
        if let gammaFocus = gammaFocus { delegate?.didReceiveGammaFocus(gammaFocus) }
        delegate?.didReceiveBrainwave(
            delta: eeg.delta.decibel,
            theta: eeg.theta.decibel,
            alpha: eeg.alpha.decibel,
            beta: eeg.beta.decibel,
            gamma: eeg.gamma.decibel
        )
        
        if let faa = eeg.faa {
            delegate?.didReceive(faa: faa)
        }
        
        delegate?.didReceiveBrainwaveHistory(
            deltaHistory: eeg.delta.history.decibels,
            thetaHistory: eeg.theta.history.decibels,
            alphaHistory: eeg.alpha.history.decibels,
            betaHistory: eeg.beta.history.decibels,
            gammaHistory: eeg.gamma.history.decibels
        )
    }

    func fftManagerDidUpdateBufferProgress(samples:Int, total:Int) {
        let safeTotal = max(total, 1)
        let progress = min(1.0, max(0.0, Double(samples) / Double(safeTotal)))

        delegate?.didReceiveEEGBufferProgress(
            samples: min(samples, safeTotal),
            total: safeTotal,
            progress: progress
        )
    }

    /* SIGNAL QUALITY RELEASE — bad news instantly, good news slowly.

     Taking the headset off drives noise straight up, correctly. But a headset lying on a table
     picks up ambient electromagnetic interference that intermittently LOOKS like clean EEG, so the
     raw value dips for a second or two before the noise returns. Every one of those dips reads
     downstream as "the signal is fine again" — notes resume, gates reopen, and the music plays to
     an empty room.

     So noise can rise instantly but only falls with a 5 s time constant, and clean is the mirror
     image: it can fall instantly but only rises over 5 s. Both express the same rule — a problem
     is believed the moment it appears, a recovery has to be sustained before it is trusted.

     Sized against the tightest consumer of these numbers, the note gate at noise >= 35: coming
     down from a headset-off reading of 100, that threshold is not crossed until about 5.3 s of
     continuously clean signal, so no realistic interference dip can restart the music. Both are
     held HERE, at the source, so the note gate, the heart/resp gates, the quiet cap, the state
     analyzer and the UI all agree on one number.

     dt is capped at 1 s so that returning from the background releases by at most one second's
     worth rather than a whole gap — erring toward keeping noise high, which is the safe side. */
    /* ADAPTIVE SENSOR WEIGHTING (Sep 2026). Every ML cycle each sensor is judged by the same
     contact-noise model — no longer only when the device average looks bad, because the whole
     point is to know which pads to LEAN ON, not just which to blame. Three outputs:

     1. Per-sensor held noise: rises instantly, releases over ~5 s (same asymmetry the old
        device-level hold had) so weights don't flicker with the raw 0-100 model output.
        A sensor with no valid spectrum reads 100 (worst) — no data is NOT clean data. (The old
        code reported 0 for a dead pad, which painted a disconnected sensor as perfect.)
     2. Contact weights into XvEEG (1.0 clean, fading to 0.0 over the 25-60 noise ramp — the
        same ramp ear trust uses): every region/device average fades a failing pad out
        proportionally while the clean sensors carry the signal.
     3. Device noise/clean = the BEST enabled sensor's noise. Noise only reads high when every
        sensor is compromised; one flaky pad no longer pushes the noise output or trips the
        global gates while three good sensors are still delivering. */
    private var heldSensorNoise: [Double] = [0.0, 0.0, 0.0, 0.0]  //TP9, AF7, AF8, TP10
    private var heartGateNoisePct: Double = 0.0  //best FOREHEAD pad — gates the PPG, which sits on the forehead
    private var lastSensorNoiseTime: TimeInterval?
    private let signalQualityReleaseSeconds: Double = 5.0
    private let sensorWeightNoiseOnset: Double = 25.0  //full weight at or below this noise
    private let sensorWeightNoiseFull: Double = 60.0   //zero weight at or above this noise

    func didReceiveMLNoise(noise: Double, clean: Double) {
        //independent per-sensor judgment, so "all loose / headset off" reads all high
        func sensorNoise(_ sensor: XvEEGSensor) -> Double {
            guard sensor.hasValidSpectrum,
                  let p = _mlManager.noiseProbability(forSpectrum: sensor.linearSpectrum) else {
                return 100.0
            }
            return p
        }
        let modelByIndex = [
            sensorNoise(eeg.TP9),
            sensorNoise(eeg.AF7),
            sensorNoise(eeg.AF8),
            sensorNoise(eeg.TP10)
        ]

        /* A MAXED-OUT PAD OVERRIDES THE MODEL. A maxed-out pad (see HeadsetOffDetector) is touching
         nothing, yet the model scores it clean on Athena and Muse S, which let a headset
         on a table read as four perfect sensors and fed that garbage into the adaptive
         averages while worn. A maxed-out pad is noise 100, and a headset judged OFF is 100
         on every pad, so the existing gates (notes, heart, quiet cap, the recorder's
         headbandOff event) all close through the path they already use. */
        let wear = offDetector.snapshot()
        eeg.isHeadsetWorn = !wear.isOff //floating pads are not muscle: no tension scores or notes
        let rawByIndex = modelByIndex.enumerated().map { index, model in
            (wear.isOff || wear.maxed[index]) ? 100.0 : model
        }

        offDetector.setRawNoise(modelByIndex) //the log shows the MODEL's view, to compare

        //asymmetric hold: up instantly, down over ~5 s; dt capped so backgrounding can't leap it
        let now = Date().timeIntervalSinceReferenceDate
        var alpha = 1.0
        if let last = lastSensorNoiseTime {
            let dt = min(max(now - last, 0.0), 1.0)
            alpha = 1 - exp(-dt / signalQualityReleaseSeconds)
        }
        lastSensorNoiseTime = now
        for index in 0..<heldSensorNoise.count {
            let raw = rawByIndex[index]
            heldSensorNoise[index] = raw >= heldSensorNoise[index]
                ? raw
                : heldSensorNoise[index] + alpha * (raw - heldSensorNoise[index])
        }

        //weights into the averaging layer, config order TP9, AF7, AF8, TP10
        let ramp = sensorWeightNoiseFull - sensorWeightNoiseOnset
        eeg.setSensorContactWeights(heldSensorNoise.map { held in
            1.0 - min(max((held - sensorWeightNoiseOnset) / ramp, 0.0), 1.0)
        })

        //device quality = best enabled sensor; clean is its mirror (the model defines clean = 100 - noise)
        let sensorsByIndex = [eeg.TP9, eeg.AF7, eeg.AF8, eeg.TP10]
        let bestNoise = sensorsByIndex.enumerated()
            .filter { $0.element.isEnabled }
            .map { heldSensorNoise[$0.offset] }
            .min() ?? 100.0
        latestNoisePct = min(max(bestNoise, 0.0), 100.0)
        latestCleanPct = 100.0 - latestNoisePct

        /* The PPG is a FOREHEAD optical sensor: both forehead EEG pads noisy is strong
         evidence the band is loose exactly where the PPG needs skin contact, even when an
         ear pad is pristine. Heart/resp gating therefore keys on the best FOREHEAD pad,
         not the best pad anywhere on the head. */
        heartGateNoisePct = min(heldSensorNoise[1], heldSensorNoise[2])

        /* Held per-sensor values published every cycle — the UI arcs now always show real
         scores. A USER-disabled sensor publishes 0 (the legacy "not judged" convention):
         the headset-fit views read this feed as "does this pad need fixing", and a pad the
         wearer deliberately turned off must not block their ready checks or raise fix-it
         tips forever. Internally its held value stays 100 so weights, the best-sensor min
         (which filters isEnabled anyway) and the ear votes all treat it as absent. */
        func published(_ index: Int, _ sensor: XvEEGSensor) -> Double {
            sensor.isEnabled ? heldSensorNoise[index] : 0.0
        }
        delegate?.didReceiveSensorNoise(
            tp9: published(0, eeg.TP9),
            af7: published(1, eeg.AF7),
            af8: published(2, eeg.AF8),
            tp10: published(3, eeg.TP10)
        )

        logSensorWeightsIfDue()
    }

    ///Adaptive-weighting log, ~every 5 s. ON for the adaptive test round — set false when done.
    private static let logSensorWeights = false
    private var lastSensorWeightLogTime: TimeInterval = 0

    private func logSensorWeightsIfDue() {
        guard Self.logSensorWeights else { return }
        let now = Date().timeIntervalSince1970
        guard now - lastSensorWeightLogTime >= 5.0 else { return }
        lastSensorWeightLogTime = now

        let ramp = sensorWeightNoiseFull - sensorWeightNoiseOnset
        func entry(_ label: String, _ index: Int) -> String {
            let weight = 1.0 - min(max((heldSensorNoise[index] - sensorWeightNoiseOnset) / ramp, 0.0), 1.0)
            return String(format: "%@ %3.0f w%.2f", label, heldSensorNoise[index], weight)
        }
        print("SENSORS | \(entry("TP9", 0)) | \(entry("AF7", 1)) | \(entry("AF8", 2)) | \(entry("TP10", 3)) | best noise \(Int(latestNoisePct.rounded()))")
    }

    ///Data-rate log: counts PSD / PPG / HEART / ACCEL sends to the delegate and prints a
    ///timestamped summary every 5 s with the measured Hz of each stream. Set false when done measuring.
    private static let logDataRates = false
    private var rateCounts: [String: Int] = [:]
    private var rateSampleCounts: [String: Int] = [:]
    private var rateByteCounts: [String: Int] = [:]
    private var rateWindowStart: TimeInterval = 0

    ///`samples` = how many raw samples the packet carried (0 = not a sample-carrying stream).
    ///`bytes` = the packet's payload size as Float32 binary (4 bytes per value) — the realistic
    ///compact upload encoding. JSON of the same numbers runs ~2-3x larger.
    private func tickRate(_ key: String, samples: Int = 0, bytes: Int = 0) {
        guard Self.logDataRates else { return }
        let now = Date().timeIntervalSince1970
        if rateWindowStart == 0 { rateWindowStart = now }
        rateCounts[key, default: 0] += 1
        if samples > 0 { rateSampleCounts[key, default: 0] += samples }
        if bytes > 0 { rateByteCounts[key, default: 0] += bytes }
        let elapsed = now - rateWindowStart
        guard elapsed >= 5.0 else { return }

        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        let stamp = formatter.string(from: Date())

        func line(_ label: String, _ keys: [String]) -> Double {
            var bytesPerSec = 0.0
            let parts = keys.compactMap { key -> String? in
                guard let count = rateCounts[key] else { return nil }
                var part = String(format: "%@ %.1f pkt/s", key, Double(count) / elapsed)
                if let sampleCount = rateSampleCounts[key] {
                    part += String(format: " %.0f smp/s", Double(sampleCount) / elapsed)
                }
                if let byteCount = rateByteCounts[key] {
                    let perEntry = Double(byteCount) / Double(count)
                    let perSec = Double(byteCount) / elapsed
                    bytesPerSec += perSec
                    part += String(format: " %.0f B/pkt %.2f KB/s", perEntry, perSec / 1024.0)
                }
                return part
            }
            if !parts.isEmpty { print("\(label) \(stamp) | " + parts.joined(separator: " | ")) }
            return bytesPerSec
        }
        //processed streams sent up to the app (fixed order so columns don't jump around)
        let processedBps = line("RATE", ["PSD", "PPG", "HEART", "ACCEL"])
        //raw ingress straight off the Bluetooth parser, before any processing.
        //rawEEG counts ALL sensors combined — divide pkt/s and smp/s by 4 for per-sensor rate.
        let rawBps = line("RAW ", ["rawEEG", "rawPPG", "rawACCEL"])
        //upload estimate: what a 10-second batch would weigh in each strategy
        print(String(
            format: "SIZE %@ | processed %.1f KB per 10s batch | raw %.1f KB per 10s batch | (Float32 binary; JSON ~2-3x)",
            stamp, processedBps * 10.0 / 1024.0, rawBps * 10.0 / 1024.0
        ))

        rateCounts = [:]
        rateSampleCounts = [:]
        rateByteCounts = [:]
        rateWindowStart = now
    }

    //MARK: - Raw data capture -
    /* The session's raw archive taps in here, at the parser, before any
     averaging, weighting or gating. Anything downstream has already been
     processed, so a raw recording made from it would not be raw.

     These fire at the full stream rate on the Bluetooth processing queue, so an
     observer must be cheap and thread safe. EEG arrives per sensor in CONFIG
     order (0 = TP9, 1 = AF7, 2 = AF8, 3 = TP10), matching every other
     per-sensor API. */
    public weak var rawDataObserver: XvMuseRawDataObserver? {
        //an observer attached after the headset was identified still needs to know it
        didSet {
            if let deviceName { rawDataObserver?.didIdentifyDevice(deviceName) }
        }
    }

    //MARK: - Raw sample accounting -
    /* Counts of raw samples that actually arrived, per stream. The session recorder
     drains these at every 10-second bundle boundary to fill in n.eegGot / n.ppgGot /
     n.imuGot and the per-channel drop counts. Counting here, at the parser, is the
     only honest place: anything further downstream has already been averaged,
     weighted or gated, so a missing sample would be invisible.

     EEG counts come back in CONFIG order (TP9, AF7, AF8, TP10) to match every other
     per-sensor API the app sees. The Muse packet order is different
     (0 = TP10, 1 = AF8, 2 = TP9, 3 = AF7), so the index is translated on the way in
     rather than leaving the caller to remember. */
    private var rawEEGSampleCounts: [Int] = [0, 0, 0, 0]
    private var rawPPGSampleCount: Int = 0
    private var rawIMUSampleCount: Int = 0
    private let rawCountLock = NSLock()

    ///Muse packet sensor index (0 = TP10 ... 3 = AF7) to config index (0 = TP9 ... 3 = TP10).
    private func configSensorIndex(fromPacketIndex packetIndex: Int) -> Int? {
        guard packetIndex >= 0, packetIndex <= 3 else { return nil }
        /* A lookup, NOT "3 - index". The packet order is not the reverse of the config
         order: reversing gets TP10 and AF8 right and swaps TP9 with AF7. That bug was
         live until 20 Sep 2026 and mislabelled those two channels in every raw archive
         file and every per-sensor sample count. Caught when lifting the EAR pads maxed out
         the channel labelled AF7. */
        return [3, 2, 0, 1][packetIndex]  //TP10, AF8, TP9, AF7
    }

    internal func countRawEEGSamples(_ count: Int, packetSensorIndex: Int) {
        guard let index = configSensorIndex(fromPacketIndex: packetSensorIndex) else { return }
        rawCountLock.lock()
        rawEEGSampleCounts[index] += count
        rawCountLock.unlock()
    }

    internal func countRawPPGSamples(_ count: Int) {
        rawCountLock.lock()
        rawPPGSampleCount += count
        rawCountLock.unlock()
    }

    internal func countRawIMUSamples(_ count: Int) {
        rawCountLock.lock()
        rawIMUSampleCount += count
        rawCountLock.unlock()
    }

    /// Sample counts since the last drain, then resets them. EEG is per sensor in
    /// config order (TP9, AF7, AF8, TP10).
    public func drainRawSampleCounts() -> (eegBySensor: [Int], ppg: Int, imu: Int) {
        rawCountLock.lock()
        let result = (eegBySensor: rawEEGSampleCounts, ppg: rawPPGSampleCount, imu: rawIMUSampleCount)
        rawEEGSampleCounts = [0, 0, 0, 0]
        rawPPGSampleCount = 0
        rawIMUSampleCount = 0
        rawCountLock.unlock()
        return result
    }

    /// Nominal per-10-seconds sample counts for the connected headset, for the
    /// bundle's expected-vs-received accounting. Measured 16 Sep 2026: EEG is
    /// 4x256 Hz everywhere; Athena delivers one pre-averaged optical channel and a
    /// slower accelerometer than the legacy headsets.
    public var expectedSampleCountsPer10s: (eeg: Int, ppg: Int, imu: Int) {
        let isAthena = connectedDeviceName == .museAthena
        return (
            eeg: 4 * 256 * 10,
            ppg: isAthena ? 640 : 1920,
            imu: isAthena ? 170 : 520
        )
    }

    /* "bp" is a FALLBACK, not a second source.

     Muse 2 and S report battery on CHAR_BATTERY; Athena on older firmware reports it as subpacket
     0x98. Both still work, and CHAR_CONTROL is shared by every model — so publishing "bp"
     unconditionally would give those devices two battery feeds that could disagree and flicker.

     Publish "bp" whenever it appears. Muse S/2 can send a real "bp" in the command response while
     the notify battery characteristic decodes to 0, so a strict primary/fallback split lets a bad
     primary value win. A recent nonzero "bp" also blocks primary zero packets from overwriting it. */
    /* MUSE BATTERY | console log for the Muse S battery that always reads 0 (1 Jan 2027, Jason). One line
       every 10 s with the battery packet as it arrived and how it was read, and one line for each status
       reply that carries a battery figure or the firmware. Switch off once the cause is found. */
    public static var logBattery = false //off 1 Jan 2027: the cause is found (shouldIgnorePrimaryBattery)
    private var _batteryLogTime = Date.distantPast
    private var lastCommandResponseBatteryTime: Date? = nil
    private var lastCommandResponseBatteryPercent: Int16? = nil
    private let commandResponseBatteryGuardSeconds: TimeInterval = 60.0

    private func didPublishCommandResponseBatteryPacket(_ percent: Int16) {
        lastCommandResponseBatteryTime = Date()
        lastCommandResponseBatteryPercent = percent
    }

    /* A ZERO FROM THE BATTERY PACKET IS NEVER A READING (1 Jan 2027, Jason: "Muse S battery always shows
       zero, even when charged"). His Muse S (firmware 2.2.5, hardware 1.6) sends a battery packet that is
       not the old layout: the number read as the percent is a steady 418 (most likely 4.18 volts), and
       the next two are a clock counting in thousandths of a second. 418 / 512 is 0, so the app showed
       0%. The true figure, 97, came once in the status reply at connection, and was protected for only
       60 s; after that the zeros took over. A headset at a true 0% is off, so a zero is now always left
       out, and the figure from the status reply stands. A Muse 2 or S whose packet does carry a
       percent is read as before. */
    private func shouldIgnorePrimaryBattery(_ percent: Int16) -> Bool {
        percent <= 0
    }

    private func resetBatteryStateForConnection() {
        lastCommandResponseBatteryTime = nil
        lastCommandResponseBatteryPercent = nil
    }

    /* Pull "bp" out of a control response. Arrives as a Double (94.44) but has also been seen as
     Int and as a String, so all three are accepted. Values outside 0-100 are rejected rather than
     clamped — a percentage that far off means the field was misread, and reporting nothing beats
     reporting a wrong number. */
    private func batteryPercentage(fromCommandResponse response: [String: Any]) -> Int16? {

        guard let raw = response["bp"] else { return nil }

        let value: Double
        switch raw {
        case let d as Double: value = d
        case let i as Int:    value = Double(i)
        case let s as String: guard let d = Double(s) else { return nil }; value = d
        default: return nil
        }

        guard value >= 0, value <= 100 else { return nil }
        return Int16(value.rounded())
    }

    /* QUIET DIAGNOSTIC — the analyzer logs the scored states; quiet's gating and smoothing live
     here, so its log does too. One line per second, one summary per 10 s window with the share of
     frames each gate actually fired, matching the state summaries' cadence. */
    private var _quietLogTime: TimeInterval = 0
    private var _quietWindowStart: TimeInterval = 0
    private var _quietRawSamples: [Double] = []
    private var _quietPubSamples: [Double] = []
    private var _quietFadedFrames: Int = 0
    private var _quietCappedFrames: Int = 0

    ///quiet logging. Off — flip on when re-tuning the quiet anchors.
    private static let logQuietLines = false
    private var _quietDbSamples: [Double] = []

    private func logQuiet(
        raw: Double,
        published: Double,
        levelDb: Double,
        faded: Bool,
        capped: Bool,
        tensionDamp: Double,
        blinkDamp: Double,
        gammaDamp: Double
    ) {
        guard Self.logQuietLines else { return }
        let now = Date().timeIntervalSince1970

        if _quietWindowStart == 0 { _quietWindowStart = now }
        _quietRawSamples.append(raw)
        _quietPubSamples.append(published)
        _quietDbSamples.append(levelDb)
        if faded { _quietFadedFrames += 1 }
        if capped { _quietCappedFrames += 1 }

        if now - _quietLogTime >= 1.0 {
            _quietLogTime = now
            /* level is the ONE number quiet measures: trimmed-mean loudness of the 2-47 Hz
             frontal spectrum, in dB. The anchors map it to the score: level <= quietDb reads
             100, level >= loudDb reads 0. damp shows the facial-stress multipliers
             (tension/blink/gamma, x1.00 = no damping); the rest of the line is gates. */
            let cal = XvEEGAnalysis.quietCalibration
            print(String(
                format: "QUIET  %3.0f (raw %3.0f) | level %+5.1fdB (anchors %+4.1f..%+4.1f) | damp t%.2f b%.2f g%.2f%@%@ | tension %3.0f blink %3.0f clean %3.0f noise %3.0f",
                published, raw,
                levelDb, cal.quietDb, cal.loudDb,
                tensionDamp, blinkDamp, gammaDamp,
                faded ? " FADED (clean<60 or tension>60)" : "",
                capped ? " CAPPED (noise>70)" : "",
                latestTensionPct, latestBlinkPct, latestCleanPct, latestNoisePct
            ))
        }

        if now - _quietWindowStart >= 10.0 {
            let count = Double(max(_quietRawSamples.count, 1))
            let sortedRaw = _quietRawSamples.sorted()
            let sortedPub = _quietPubSamples.sorted()
            func pct(_ sorted: [Double], _ p: Double) -> Double {
                sorted.isEmpty ? 0 : sorted[min(Int((Double(sorted.count - 1) * p).rounded()), sorted.count - 1)]
            }
            //the dB distribution is the tuning payload: set quietDb near a settled state's p10
            //and loudDb near an active state's p90, and the score will separate the two
            let sortedDb = _quietDbSamples.sorted()
            print(String(
                format: "QUIET SUMMARY  | frames %3d | level dB med %+5.1f p10 %+5.1f p90 %+5.1f | raw med %3.0f p10 %3.0f p90 %3.0f | published med %3.0f p10 %3.0f p90 %3.0f | faded %2.0f%% capped %2.0f%%",
                _quietRawSamples.count,
                pct(sortedDb, 0.5), pct(sortedDb, 0.1), pct(sortedDb, 0.9),
                pct(sortedRaw, 0.5), pct(sortedRaw, 0.1), pct(sortedRaw, 0.9),
                pct(sortedPub, 0.5), pct(sortedPub, 0.1), pct(sortedPub, 0.9),
                Double(_quietFadedFrames) / count * 100.0,
                Double(_quietCappedFrames) / count * 100.0
            ))
            _quietWindowStart = now
            _quietRawSamples.removeAll(keepingCapacity: true)
            _quietPubSamples.removeAll(keepingCapacity: true)
            _quietDbSamples.removeAll(keepingCapacity: true)
            _quietFadedFrames = 0
            _quietCappedFrames = 0
        }
    }

    /* GAMMA FOCUS — the positive reading of the same evidence dreamy uses as a veto.

     High broadband gamma with a relaxed face is fast cortical activity: hard engagement, the
     coding-style concentration that the labeled corpus showed at gamma median +4.1 dB while every
     restful state sat at or below +1.3. Published as its own 0-100 state so it can be sonified
     independently of the detail-window focus score; the two will often overlap, by design.

     THE TENSION GATE IS NOT OPTIONAL. The tension EMG band (20-35 Hz) and the gamma band
     (31-44 Hz) physically overlap, so a jaw clench floods this measure with muscle, not brain.
     Tension therefore fades the score toward zero from 30% and fully by 70% — same shape as the
     RelaxedStateGate but with no floor, because a fake gamma reading has no display value.

     Anchors (1.5..4.5 dB) were measured on the Muse 2 corpus. Gamma on the Athena runs about
     2.2 dB lower at rest (-3.9 median vs the Muse 2's -1.7), so device identification installs
     per-device anchors — see deviceStateTuningDefaults, same arrangement as quiet's. */
    //MARK: - Runtime state tuning API

    /* Live tuning for the state-detection pipeline. Keys, defaults and ranges are declared in
     XvEEGStateTuningParameter.all (bottom of this file) — the app's tuning panel renders itself
     from that list. Routing:
       gamma.*                       -> the gammaFocus mapping below
       quiet.*                       -> XvEEGAnalysis.quietCalibration (override survives device re-identification)
       gates.* / med.* / focus.* / dreamy.* -> EEGStateAnalyzer / EEGStateScorer */
    public func setStateTuning(key: String, value: Double) {
        guard value.isFinite else { return }
        switch key {
        case "gamma.lowDb": gammaFocusLowDb = value
        case "gamma.highDb": gammaFocusHighDb = value
        case "gamma.smoothing": gammaFocusSmoothing = value
        case "gamma.tensionGateOnset": gammaTensionGateOnset = value
        case "gamma.tensionGateFull": gammaTensionGateFull = value
        case "quiet.quietDb": quietDbOverride = value; refreshQuietCalibration()
        case "quiet.loudDb": loudDbOverride = value; refreshQuietCalibration()
        default: _stateAnalyzer.setTuning(key: key, value: value)
        }
    }

    /* Performer's manual heart-rate offset, in BPM. Set from the diagnostic UI's OFF +/- control.

     Applied inside the PPG analyzer so beat strength sees it too; the app adds the same offset to
     the BPM number it publishes downstream. Unlike the measured rate, the offset is never capped —
     it exists precisely to reach output levels a resting heart will not produce on stage. */
    public func set(heartRateOffsetBPM: Double) {
        guard heartRateOffsetBPM.isFinite else { return }
        _ppg.set(heartRateOffsetBPM: heartRateOffsetBPM)
        _testPPG.set(heartRateOffsetBPM: heartRateOffsetBPM)
    }

    /* HR-corrected HRV master curve (the wearer's personal RMSSD-vs-heart-rate baseline).
     The curve improves the longer it accumulates, so the app should snapshot it periodically
     and restore it at launch — restore REPLACES the in-memory curve, so do it before the
     session generates beats. The snapshot is 40 doubles (20 bin values + 20 counts). */
    public func hrvMasterCurveSnapshot() -> [Double] {
        return _ppg.hrvMasterCurveSnapshot()
    }

    public func restoreHRVMasterCurve(_ snapshot: [Double]) {
        _ppg.restoreHRVMasterCurve(snapshot)
    }

    /* Return one parameter to its code default. For most keys the descriptor default IS the
     code default, so a plain set suffices — but the quiet anchors are PER-DEVICE (muse2 -0.5/2.5,
     museS -0.5/2.5, athena -5.5/-1.5), so resetting them must CLEAR the user override and restore
     the identified device's own calibration, not install the descriptor (muse2) numbers. */
    public func resetStateTuning(key: String) {
        switch key {
        case "quiet.quietDb":
            quietDbOverride = nil
            refreshQuietCalibration()
        case "quiet.loudDb":
            loudDbOverride = nil
            refreshQuietCalibration()
        default:
            /* Device-calibrated keys reset to the IDENTIFIED device's default, not the
             descriptor's (which carries the Muse 2 corpus numbers) — same rule as quiet. */
            if let deviceDefault = deviceStateTuningDefaults[key] {
                setStateTuning(key: key, value: deviceDefault)
            } else if let param = XvEEGStateTuningParameter.all.first(where: { $0.key == key }) {
                setStateTuning(key: key, value: param.defaultValue)
            }
        }
    }

    /* Per-component user overrides of the quiet calibration anchors. Held separately from the
     device default so (a) the device-identification sites don't stomp a user's live tuning if
     the device re-identifies mid-session, and (b) resetting one component restores THAT device's
     default for it while keeping the other component's override. */
    private var quietDbOverride: Double?
    private var loudDbOverride: Double?
    private var deviceDefaultQuietCalibration: XvEEGAnalysis.QuietCalibration = .legacy

    private func refreshQuietCalibration() {
        XvEEGAnalysis.quietCalibration = XvEEGAnalysis.QuietCalibration(
            quietDb: quietDbOverride ?? deviceDefaultQuietCalibration.quietDb,
            loudDb: loudDbOverride ?? deviceDefaultQuietCalibration.loudDb
        )
    }

    private func applyQuietCalibration(deviceDefault: XvEEGAnalysis.QuietCalibration) {
        deviceDefaultQuietCalibration = deviceDefault
        refreshQuietCalibration()
    }

    /* PER-DEVICE STATE-DETECTION DEFAULTS — the anchors that read RAW dB, which is the one
     scale the headsets disagree on. The detrended residual measures (meditation, focus shape,
     dreamy's theta lead) self-normalize and need none of this.

     Measured 14-15 Sep 2026, same-brain A/B/C sessions (one wearer, all three headsets back
     to back). Front gamma beds: Athena ~2 dB below the Muse 2 (session medians -0.2 vs +1.8;
     corpus rest -3.9 vs -1.7), the Muse S ~1.5 dB ABOVE it (+3.2) — the S is the hottest of
     the three, not the middle, and on inherited Muse 2 anchors its dreamy detector sat at
     LIMIT calmGamma in ~85% of windows. Athena 8-20 Hz detail power runs about half a log10
     unit low; the S's is close enough to the Muse 2's to share anchors.

     Applied through setStateTuning at identification so the tuning panel shows the live
     values; resetStateTuning restores the identified device's entry from this table. A swap
     to another headset mid-session re-applies that device's defaults, which also overwrites
     any live tuning of these keys — accepted: a headset change invalidates those tweaks anyway. */
    private static let baseStateTuningDefaults: [String: Double] = [
        "gamma.lowDb": 1.5, "gamma.highDb": 4.5,
        "dreamy.gammaLowDb": 2.0, "dreamy.gammaHighDb": 4.0,
        "gates.intensityLowLogPower": 0.0, "gates.intensityHighLogPower": 3.0,
    ]
    private static let athenaStateTuningDefaults: [String: Double] = [
        "gamma.lowDb": -0.7, "gamma.highDb": 2.3,
        "dreamy.gammaLowDb": -0.2, "dreamy.gammaHighDb": 1.8,
        "gates.intensityLowLogPower": -0.5, "gates.intensityHighLogPower": 2.5,
    ]
    private static let museSStateTuningDefaults: [String: Double] = [
        "gamma.lowDb": 3.0, "gamma.highDb": 6.0,
        "dreamy.gammaLowDb": 3.5, "dreamy.gammaHighDb": 5.5,
        "gates.intensityLowLogPower": 0.0, "gates.intensityHighLogPower": 3.0,
    ]
    private var deviceStateTuningDefaults: [String: Double] = [:]

    private func applyStateCalibration(deviceDefaults: [String: Double]) {
        deviceStateTuningDefaults = deviceDefaults
        for (key, value) in deviceDefaults {
            setStateTuning(key: key, value: value)
        }
    }

    private var latestPublishedGammaPct: Double = 0.0
    //runtime-tunable via setStateTuning ("gamma.*" keys)
    private var gammaFocusSmoothing: Double = 0.10
    private var gammaFocusLowDb: Double = 1.5
    private var gammaFocusHighDb: Double = 4.5
    private var gammaTensionGateOnset: Double = 30.0
    private var gammaTensionGateFull: Double = 70.0

    /* Steps the gamma focus smoothing and returns the clamped 0-100 value, or nil when the
     input is not finite (then nothing is published, as before). The delegate call lives at
     the call site so the "state" stage times only the smoothing (13 Oct 2026). */
    private func updateGammaFocus(gammaDb: Double) -> Double? {
        guard gammaDb.isFinite else { return nil }

        let span = max(gammaFocusHighDb - gammaFocusLowDb, 1e-6)
        let raw = min(max((gammaDb - gammaFocusLowDb) / span, 0.0), 1.0)

        let tensionGateSpan = max(gammaTensionGateFull - gammaTensionGateOnset, 1e-6)
        let tensionAmount = min(max((latestTensionPct - gammaTensionGateOnset) / tensionGateSpan, 0.0), 1.0)
        let target = raw * (1.0 - tensionAmount) * 100.0

        latestPublishedGammaPct += gammaFocusSmoothing * (target - latestPublishedGammaPct)
        return min(max(latestPublishedGammaPct, 0.0), 100.0)
    }

    /* Facial-stress damping ramps for quiet (Sep 2026, by request): tension, blinking, and
     gamma are all face/arousal evidence, and a face under load is not a quiet mind even when
     the broadband dB happens to read low. Each factor scales quiet from x1.0 at its onset to
     x0.0 at full; the three multiply, so any one of them can take quiet out alone.

     Yes, tension partly double-counts (a clench also raises the 20-35 Hz stretch of the level
     measure) — that is now deliberate: quiet should be the hardest state to earn, and facial
     stress should kill it from both directions. Blink damping is safe again because the
     published value is smoothed over seconds, so a single blink barely dents it — only
     SUSTAINED eye activity pulls quiet down. Gamma uses the published gammaFocus score, which
     is per-device anchored and already smoothed. */
    private let quietTensionDampOnset: Double = 20.0
    private let quietTensionDampFull: Double = 60.0
    /* Blink damping reads a SLOW average of the blink score, not the instant value
     (26 Sep 2026). The instant value hits 100 on every ordinary blink, which zeroed the
     quiet target and dropped a settled reading from the 70s to the teens in two seconds,
     several times a minute. A single blink barely moves the average; only sustained eye
     movement climbs past the onset. So quiet now describes the state and not the twitch. */
    private var blinkForQuietDamp: Double = 0
    private let blinkForQuietDampSmoothing: Double = 0.03
    private let quietBlinkDampOnset: Double = 30.0
    private let quietBlinkDampFull: Double = 80.0
    private let quietGammaDampOnset: Double = 30.0
    private let quietGammaDampFull: Double = 80.0

    private func stressDamp(_ value: Double, onset: Double, full: Double) -> Double {
        guard full > onset else { return value >= full ? 0.0 : 1.0 }
        return 1.0 - min(max((value - onset) / (full - onset), 0.0), 1.0)
    }

    private func gatedQuiet(fromRawQuiet rawQuiet: Double, levelDb: Double) -> Double {
        var quiet = rawQuiet

        //an unusable signal can't be called quiet, whatever the numbers say
        let faded = shouldFadeCleanStateValues
        let capped = !faded && latestNoisePct > 70.0
        if faded {
            quiet = 0.0
        } else if capped {
            quiet = min(quiet, 30.0)
        }

        //facial stress is not a quiet mind — see the damping comment above
        let tensionDamp = stressDamp(latestTensionPct, onset: quietTensionDampOnset, full: quietTensionDampFull)
        blinkForQuietDamp += blinkForQuietDampSmoothing * (latestBlinkPct - blinkForQuietDamp)
        let blinkDamp = stressDamp(blinkForQuietDamp, onset: quietBlinkDampOnset, full: quietBlinkDampFull)
        let gammaDamp = stressDamp(latestPublishedGammaPct, onset: quietGammaDampOnset, full: quietGammaDampFull)
        quiet *= tensionDamp * blinkDamp * gammaDamp

        let target = min(max(quiet, 0.0), 100.0)
        let smoothing = target < latestPublishedQuietPct ? quietFallSmoothing : quietRecoverSmoothing
        latestPublishedQuietPct = (smoothing * target) + ((1.0 - smoothing) * latestPublishedQuietPct)
        let published = min(max(latestPublishedQuietPct, 0.0), 100.0)

        logQuiet(
            raw: rawQuiet,
            published: published,
            levelDb: levelDb,
            faded: faded,
            capped: capped,
            tensionDamp: tensionDamp,
            blinkDamp: blinkDamp,
            gammaDamp: gammaDamp
        )
        return published
    }

    /* What is allowed to disqualify a quiet reading. Used only by gatedQuiet.

     BLINK NO LONGER COUNTS. A blink is a sub-second transient, but this gate slams quiet to zero
     outright, and blink crosses its threshold constantly during ordinary wear — so a value meant
     to describe a settled mind was being knocked flat several times a minute by nothing more than
     normal eye movement. Quiet is a wideband loudness average; a blink barely moves it. Screening
     the frame out was doing far more damage to the reading than the artifact ever did.

     Muscle tension stays, because a clench genuinely does fill the band being measured, and poor
     signal quality stays because an unusable signal cannot be called quiet whatever it reads. */
    private var shouldFadeCleanStateValues: Bool {
        latestCleanPct < 60.0 ||
        latestTensionPct > 60.0
    }

    func didReceiveBrainwaveState(meditation: Double, focus: Double, dreamy: Double) {
        delegate?.didReceiveBrainwaveState(meditation: meditation, focus: focus, dreamy: dreamy)
    }

    func didReceiveBrainwaveDimensions(tiltHz: Double, steadiness: Double, intensity: Double, spreadHz: Double, confidence: Double, rhythmHz: Double, rhythmSlowHz: Double) {
        delegate?.didReceiveBrainwaveDimensions(
            tiltHz: tiltHz,
            steadiness: steadiness,
            intensity: intensity,
            spreadHz: spreadHz,
            confidence: confidence,
            rhythmHz: rhythmHz,
            rhythmSlowHz: rhythmSlowHz
        )
    }

    func didReceiveStateTuningReadout(_ readout: [String: Double]) {
        delegate?.didReceiveStateTuningReadout(readout)
    }

    public func didReceiveEEGNoteTrigger(_ trigger: XvEEGNoteTrigger) {
        delegate?.didReceiveEEGNoteTrigger(trigger)
    }

    public func didReceiveEEGNoteOff(band: XvEEGBand) {
        delegate?.didReceiveEEGNoteOff(band: band)
    }
    
    //MARK: - Athena
    //packets received from Athena and passed up to the parent app
    func didReceiveAthenaEEGBuffer(
        packetIndex:UInt8,
        timestamp:TimeInterval,
        sensor: Int,
        samples: [Float]
    ) {
        guard !samples.isEmpty else {
            print("XvMuse: Error: Athena EEG buffer is empty")
            return
        }

        //one Float to Double conversion for all three consumers; none of them mutates it (13 Oct 2026)
        let doubles:[Double] = samples.map { Double($0) }

        tickRate("rawEEG", samples: samples.count, bytes: samples.count * 4)
        countRawEEGSamples(samples.count, packetSensorIndex: sensor)
        if let index = configSensorIndex(fromPacketIndex: sensor) {
            timed("off detector") { offDetector.addEEG(configSensorIndex: index, samples: doubles) }
        }
        if let observer = rawDataObserver, let index = configSensorIndex(fromPacketIndex: sensor) {
            timed("raw record") {
                observer.didReceiveRawEEG(
                    configSensorIndex: index,
                    samples: doubles,
                    deviceTime: timestamp
                )
            }
        }

        /* Recorded above. The samples always go into the FFT window so it stays contiguous;
         epochs, transforms and the publish run only for live data the machine is keeping up
         with: not during a delivery burst, and not while a backlog is being worked off
         (13 Oct 2026). */
        let analyse = !isDiscardingBacklog && !isCatchingUp

        let eegPacket = MuseEEGPacket(
            packetIndex: UInt16(packetIndex),
            sensor: sensor,
            timestamp: timestamp,
            samples: doubles
        )

        timed("fft") { _eeg.update(withFFTResultSet: processFFT(eegPacket, allowEpoch: analyse)) }

        // AF7 is the final sensor in the legacy publish cycle.
        if sensor == 3 && analyse {
            processAndPublishEEGData(from: convert(museEEG: _eeg))
        }
    }
    
    //Athena parser creates and sends a Muse PPG packet
    //includes the sensor num, timestamp, and with a single sample or array of samples
    func didReceiveAthena(ppgPacket: MusePPGPacket) { timed("ppg") { handleAthena(ppgPacket: ppgPacket) } }
    private func handleAthena(ppgPacket: MusePPGPacket) {

        tickRate("rawPPG", samples: ppgPacket.samples.count, bytes: ppgPacket.samples.count * 4)
        countRawPPGSamples(ppgPacket.samples.count)
        offDetector.addPPG(samples: ppgPacket.samples)
        rawDataObserver?.didReceiveRawPPG(
            channelIndex: ppgPacket.sensor,
            samples: ppgPacket.samples,
            deviceTime: ppgPacket.timestamp
        )

        //recorded above, analysed only if this is live data rather than a backlog burst
        guard !isDiscardingBacklog else {
            _ppg.noteDiscarded(ppgPacket: ppgPacket) //the HRV engine counts the hole and times no beat across it (27 Dec 2026)
            return
        }

        /* Catch-up (13 Oct 2026): the beat detector still sees every sample and heart events
         still go out, but the waveform arrays are neither built nor delivered. */
        let buildStreams = !isCatchingUp
        defer { deliverNewHRVReading(from: _ppg) } //every 5 s of signal, heart events or none (27 Dec 2026)

        // Feed Athena PPG packet into MusePPG processor to detect blood flow, resp, and heart beats
        if let ppgResult:MusePPGResult = _ppg.update(
            withPPGPacket: ppgPacket,
            allowsHeartMetrics: heartGateNoisePct <= 35.0 && latestTensionPct < heartTensionThreshold,
            allowsRespMetrics: heartGateNoisePct <= 35.0,
            buildStreams: buildStreams
        ) {
            
            //if streams are valid...
            if buildStreams, let ppgStreams:MusePPGStreams = ppgResult.streams {

                //send blood flow and resp streams to parent
                tickRate("PPG", bytes: (ppgStreams.bloodFlow.count + ppgStreams.resp.count) * 4)
                delegate?.didReceive(ppgStreams: convert( musePPGStreams: ppgStreams))
            }
            
            //if heart event is valid...
            if let ppgHeartEvent:MusePPGHeartEvent = ppgResult.heartEvent {
                //send up to parent
                //print("XvMuse: Athena heart event: BPM;", ppgHeartEvent.bpm, "Str:", ppgHeartEvent.pulseStrength, "HRV SDNN", ppgHeartEvent.sdnn )
                tickRate("HEART", bytes: 16) //bpm, strength, sdnn, hrvBaseline as Float32
                offDetector.noteHeartbeat()
                delegate?.didReceive(ppgHeartEvent: convert(musePPGHeartEvent: ppgHeartEvent))
            }
        }
    }
    
    func didReceiveAthena(accelPacket: MuseAccelPacket) { timed("accel") { handleAthena(accelPacket: accelPacket) } }
    private func handleAthena(accelPacket: MuseAccelPacket) {
        tickRate("rawACCEL", samples: 1, bytes: 12) //one xyz sample per packet, 3 x Float32
        countRawIMUSamples(1)
        offDetector.addAccel(x: accelPacket.x, y: accelPacket.y, z: accelPacket.z)
        rawDataObserver?.didReceiveRawIMU(
            x: accelPacket.x,
            y: accelPacket.y,
            z: accelPacket.z,
            deviceTime: Date().timeIntervalSince1970
        )
        //recorded above, analysed only if this is live data rather than a backlog burst
        guard !isDiscardingBacklog else { return }

        /* The movement value is kept current through catch-up too (27 Dec 2026). The HRV engine
         takes every PPG sample in catch-up, and it leaves out beats near head movement, so it
         needs the movement of those seconds as well. It is cheap (a range over 32 samples).
         Only the publishing still waits for catch-up to end. */
        let museAccel = _accel.update(withAccelPacket: accelPacket)
        _ppg.addMovement(museAccel.movement)
        guard !isCatchingUp else { return }

        //convert to xvaccel, and send to parent
        let _accelPacket = convert(museAccelPacket: museAccel)
        tickRate("ACCEL", bytes: 16) //x, y, z, movement as Float32
        delegate?.didReceive(accelPacket: _accelPacket)
    }
    
    func didReceiveAthena(batteryPacket: XvBatteryPacket) {
        delegate?.didReceive(batteryPacket: batteryPacket)
    }

    
    //MARK: - Test Data
    //only engage test data objects when called directly from external program
    private let _testEEGData:[TestEEGData] = [
        
        //ACTIVE SETS
        
        //NOISE
        TestEEGNoiseData(name: "Noise"),
//        TestEEGLooseFitData(name:"Loose"),
        TestEEGStressData(name: "Tension"), //"Stress" until 30 Dec 2026 (Jason: the apps show these names as they are, by position)
//        TestEEGJawData(name: "Jaw"),
//        TestEEGForeheadData(name: "Forehead"),
//        TestEEGBlinksData(name: "Blinks"),
//        
        
        TestEEGRapidBetaGammaData(name: "Rapid beta"), //set 3, T+3. Faela's Active Mind step, 27 Nov 2026: hyper focus (added 29 Nov 2026)
        TestEEGCodingData(name:"Focus"), //"Coding" until 30 Dec 2026
//        TestEEGRestingFocusData(name: "Resting Focus"), //not active (30 Dec 2026, Jason: off so the set numbers run 1 to 7 with no gaps)
//
//        TestEEGGammaBurstData(name: "Gamma Bursts")
        
//        TestEEGHoldingBreathData(name: "Holding Breath"), //active
        TestEEGClearMindData(name:"Clear"), //active
//        TestEEGEyesClosedData(name: "Eyes Closed"), //not active
        TestEEGMeditationData(name: "Meditation"), //active
//        TestEEGTiredData(name: "Tired"), //not active (30 Dec 2026, Jason)
        TestEEGFallingAlseepData(name: "Sleep"), //"Falling Asleep" until 30 Dec 2026
//        TestEEGSleepingData(name: "Sleeping"),
        
        // WARNING - large, deactivated sets
        //these files are too large for file indexing
        //commented these out inside of each file unless needed, one at a time
//        TestEEGReadingNewsData(name: "Reading News"),
//        TestEEGSocialMediaData(name:"Social Media"),
        //TestEEGTypingEmailData(name: "Typing Emails"),
        
        //TestEEGArousalData(name: "Arousal"),
        //TestEEGCoffeeData(name: "Coffee"),
        
    ]
    private let _testPPGData:[TestPPGData] = [
   //     TestPPGNoiseData(),
//        TestPPGLooseFitData(),
 //       TestPPGStressData(),
        TestPPGMeditationData(),
        TestPPGMeditationData(),
        TestPPGMeditationData(),
        TestPPGMeditationData(),
        TestPPGMeditationData(),
        TestPPGMeditationData(),
        TestPPGMeditationData(),
        TestPPGMeditationData(),
        TestPPGMeditationData(),
//        TestPPGTiredData(),
//        TestPPGFallingAsleepData(),
//        TestPPGSleepingData(),
        
        
    ]
    
    ///How many test sets are active: set 1 is the first in the list above, set testEEGSetCount the last (30 Dec 2026).
    public var testEEGSetCount: Int { _testEEGData.count }

    public func getTestEEGName(id:Int) -> String {
        //keep in bounds
        var dataID:Int = id-1
        if (dataID >= _testEEGData.count) {
            print("XvMuse: getTestEEG(id): Error: ID", dataID, "out of bounds of", _testEEGData.count, "- Using array max")
            dataID = _testEEGData.count-1
        }
        return _testEEGData[dataID].getName()
    }
    public func getTestEEG(id:Int) -> XvEEGPacket {
        return getTestEEG(id: id, allowEpoch: true)
    }

    ///allowEpoch false (13 Oct 2026): the test samples go into the FFT window, nothing is transformed.
    internal func getTestEEG(id:Int, allowEpoch:Bool) -> XvEEGPacket {
        
        //keep in bounds
        var dataID:Int = id-1
        if (dataID >= _testEEGData.count) {
            print("XvMuse: getTestEEG(id): Error: ID", dataID, "out of bounds of", _testEEGData.count, "- Using array max")
            dataID = _testEEGData.count-1
        }
        
        //loop through all four sensors, getting test data and processing it via FFT
        for i:Int in 0..<4 {
            let testEEGPacket:MuseEEGPacket = _testEEGData[dataID].getPacket(for: i)
            _testEEG.update(withFFTResultSet: processFFT(testEEGPacket, allowEpoch: allowEpoch))
        }
        //after the four sensors are processed, return the object to use by the application
        return convert(museEEG: _testEEG)
        
    }
    
    private var testPPGInit:Bool = false
    public func processTestPPG(id:Int) {
        
        if (!testPPGInit){
            _testPPG.set(deviceName: .muse2)
            testPPGInit = true
        }
       
        //keep in bounds
        var dataID:Int = id-1
        if (dataID >= _testPPGData.count) {
            print("XvMuse: getTestPPG(id): Error: ID", dataID, "out of bounds of", _testPPGData.count, "- Using array max")
            dataID = _testPPGData.count-1
        }
        
        //process middle sensor
        let testPPGPacket:MusePPGPacket = _testPPGData[dataID].getPacket()
        
        if let testPPGResult:MusePPGResult = _testPPG.update(
            withPPGPacket: testPPGPacket,
            allowsHeartMetrics: heartGateNoisePct <= 35.0 && latestTensionPct < heartTensionThreshold,
            allowsRespMetrics: heartGateNoisePct <= 35.0
        ) {
            
            //if streams are valid...
            if let testPPGStreams:MusePPGStreams = testPPGResult.streams {
                //send blood flow and resp streams to parent
                delegate?.didReceive(ppgStreams: convert(musePPGStreams: testPPGStreams))
            }
            
            //if heart event is valid...
            if let testPPGHeartEvent:MusePPGHeartEvent = testPPGResult.heartEvent {
                //send up to parent
                delegate?.didReceive(ppgHeartEvent: convert(musePPGHeartEvent: testPPGHeartEvent))
            }
        }
        //the test set's HRV reading, as a headset's (27 Dec 2026). The set plays 60 samples a
        //second and the engine counts 64, so a reading comes every 5.3 s here
        deliverNewHRVReading(from: _testPPG)
    }
    
    //MARK: - BLUETOOTH CONNECTION
    public var connected:Bool = false
    
    func isAttemptingConnection() {
        delegate?.museIsAttemptingConnection()
    }
    
    public func isConnecting() {
        delegate?.museIsConnecting()
    }
    
    public func didConnect() {
    
        connected = true
        setLastDataUptime(ProcessInfo.processInfo.systemUptime) //the clock starts at connection, so a headset that never sends is seen too
        resetBatteryStateForConnection()
        processingQ.async { [weak self] in self?.resetProcessingLoad() } //load governor back to full, with grace (13 Oct 2026)
        
        //communication protocol
        //https://sites.google.com/a/interaxon.ca/muse-developer-site/muse-communication-protocol
        
        //version handshake, set to v2
        processingQ.asyncAfter(deadline: .now() + 0.5) {
            self.bluetooth.versionHandshake()
        }
        
        //config commands, if desired
        processingQ.asyncAfter(deadline: .now() + 0.9) { [self] in
            
            //uncomment to turn off PPG
            //setting the preset turns off the PPG
            //bluetooth.set(preset: XvMuseConstants.PRESET_20)
            
            //print("Version?", majorVersion, minorVersion)
            if (deviceName == .museS) {
                print("XvMuse: Using MuseS preset 51")
                bluetooth.set(preset: XvMuseConstants.PRESET_51)
            } else if (deviceName == .museAthena) {
                print("XvMuse: Init Athena")
                bluetooth.athenaInitializeAndStart()
            }
            
            
            //sets host platform to Mac
            //bluetooth.set(hostPlatform: XvMuseConstants.HOST_PLATFORM_MAC)
        }
        
        //get status
        processingQ.asyncAfter(deadline: .now() + 1.2) {
            self.bluetooth.controlStatus()
        }
        
        //notify delegate
        delegate?.museDidConnect()
    }
    
    public func didDisconnect() {
        connected = false
        setLastDataUptime(0)
        resetBatteryStateForConnection()
        processingQ.async { [weak self] in self?.resetProcessingLoad() } //(13 Oct 2026)
        delegate?.museDidDisconnect()
    }
    
    public func didLoseConnection() {
        connected = false
        setLastDataUptime(0)
        resetBatteryStateForConnection()
        processingQ.async { [weak self] in self?.resetProcessingLoad() } //(13 Oct 2026)
        delegate?.museLostConnection()
    }
    
    
    //MARK: - Thread -
    // Single lane for all DSP + parsing (keeps _fft/history thread-safe)
    private let processingQ = DispatchQueue(label: "com.primaryassembly.xvmuse.processing", qos: .userInitiated)

    //MARK: Processing load (Odyssey, 13 Oct 2026, additive, testing)
    ///MUSE LOAD | console log: seconds of the last two spent parsing and analysing, and the packets it took. Off by default.
    public static var logProcessingLoad = false
    private var processingSeconds: Double = 0
    private var processingBlocks = 0
    private var processingWindowStart: Double = 0
    private var longestQueueWait: Double = 0
    private var latestQueueWait: Double = 0

    /* STAGES (13 Oct 2026, testing, additive): seconds per window spent in each part of the
     processing block, so the MUSE LOAD line says where the time goes. All on the processing
     queue, so no locking. Off with logProcessingLoad. */
    private var stageSeconds: [String: Double] = [:]
    private let stageOrder = ["parse", "fft", "eeg analysis", "ml", "state", "app delegates", "ppg", "accel", "off detector", "raw record"]

    @inline(__always) private func timed<T>(_ stage: String, _ body: () -> T) -> T {
        guard Self.logProcessingLoad else { return body() }
        let start = ProcessInfo.processInfo.systemUptime
        let result = body()
        stageSeconds[stage, default: 0] += ProcessInfo.processInfo.systemUptime - start
        return result
    }

    private var stagesLine: String {
        stageOrder.compactMap { name in stageSeconds[name].map { String(format: "%@ %.2f", name, $0) } }.joined(separator: ", ")
    }

    ///How long a packet sat in the queue before its turn: the lag the whole app inherits.
    private func noteQueueWait(_ seconds: Double) {
        guard Self.logProcessingLoad else { return }
        latestQueueWait = seconds
        longestQueueWait = max(longestQueueWait, seconds)
    }

    private func noteProcessingTime(since start: Double) {
        guard Self.logProcessingLoad else { return }
        let now = ProcessInfo.processInfo.systemUptime
        processingSeconds += now - start
        processingBlocks += 1
        if processingWindowStart == 0 { processingWindowStart = now }
        let window = now - processingWindowStart
        guard window >= 2 else { return }
        print(String(format: "MUSE LOAD | %.2f s of %.1f s on the processing queue (%.0f%% of a core), %d packets | queue wait: latest %.2f s, longest %.2f s | level %@ | epochs/sensor %d | stages (s): %@", processingSeconds, window, processingSeconds / window * 100, processingBlocks, latestQueueWait, longestQueueWait, lastLoadLevel.name, epochsForSensor3, stagesLine))
        processingSeconds = 0; processingBlocks = 0; processingWindowStart = now; longestQueueWait = 0; stageSeconds = [:]; epochsForSensor3 = 0
    }
    
    //MARK: - MOCK DATA -
    //if the muse disconnects, this pipes in test EEG data until the muse can reconnect
    fileprivate var eegTestDataLoop:Timer = Timer()
    fileprivate var ppgTestDataLoop:Timer = Timer() //PPG has its own timer interval
    fileprivate var testDataSet:Int = 0

    /* Tracked with a flag rather than by asking the Timers: these are non-optional placeholders
     before the first start, and the parse hot path checks this on every notification — a Bool
     read is free. */
    fileprivate var isTestDataRunning:Bool = false
    ///See the parser (30 Dec 2026): true drops the headset's packets without disconnecting it. Off by default.
    public var liveDataMuted:Bool = false

    public func startTestData(set:Int){
        print("MuseHelper: startTestData: Set", set)
        testDataSet = set
        isTestDataRunning = true
        processingQ.async { [weak self] in self?.resetProcessingLoad() } //load governor back to full, with grace (13 Oct 2026)

        eegTestDataLoop.invalidate()
        eegTestDataLoop = Timer.scheduledTimer(timeInterval: 0.05, target: self, selector: #selector(generateTestEEGData), userInfo: nil, repeats: true)
        ppgTestDataLoop.invalidate()
        ppgTestDataLoop = Timer.scheduledTimer(timeInterval: 0.10, target: self, selector: #selector(generateTestPPGData), userInfo: nil, repeats: true)
        
    }
    
    /* The timers fire on the MAIN run loop, but the pipeline they drive mutates the same
     state (sensor spectra, heldSensorNoise, region caches, analyzers) that live packets
     mutate on processingQ — so the work is dispatched onto processingQ to keep the "single
     lane for all DSP + parsing" rule true during test playback and the test/live handoff. */
    @objc public func generateTestEEGData() {
        let enqueuedAt = ProcessInfo.processInfo.systemUptime //the wait in the queue (13 Oct 2026)
        processingQ.async { [weak self] in
            guard let self else { return }
            let now = ProcessInfo.processInfo.systemUptime
            let queueWait = now - enqueuedAt
            self.noteQueueWait(queueWait)
            //the governor sees test ticks the same way; test data has no burst flag
            self.applyProcessingLoad(queueWait: queueWait, now: now)
            if self.isCatchingUp {
                //ingest only: the samples keep the FFT window contiguous, nothing is published
                _ = self.getTestEEG(id: self.testDataSet, allowEpoch: false)
            } else {
                //grabs pre-recorded EEG data from muse framework
                self.processAndPublishEEGData(from: self.getTestEEG(id: self.testDataSet))
            }
        }
    }
    @objc func generateTestPPGData() {
        processingQ.async { [weak self] in
            //processes pre-recorded PPG data from muse framework
            //note: delegate callbacks happen inside the processTestPPG func
            self?.processTestPPG(id: self?.testDataSet ?? 0)
        }
    }

    public func stopTestData(){
        eegTestDataLoop.invalidate()
        ppgTestDataLoop.invalidate()
        isTestDataRunning = false
        processingQ.async { [weak self] in self?.resetProcessingLoad() } //(13 Oct 2026)
    }

    
    //MARK: - Converters -
    
    //ordered left ear, left forehead, right forehead, right ear
    private func convert(museEEG:MuseEEG) -> XvEEGPacket {
        
        return XvEEGPacket(
            
            sensors: [
                XvEEGSensorPacket(
                    area: XvEEGScalpLocation.TP.rawValue,
                    index: 9,
                    spectrum: museEEG.TP9.linearSpectrum,
                    detailSpectrum: museEEG.TP9.detailLinearSpectrum
                ),
                XvEEGSensorPacket(
                    area: XvEEGScalpLocation.AF.rawValue,
                    index: 7,
                    spectrum: museEEG.AF7.linearSpectrum,
                    detailSpectrum: museEEG.AF7.detailLinearSpectrum
                ),
                XvEEGSensorPacket(
                    area: XvEEGScalpLocation.AF.rawValue,
                    index: 8,
                    spectrum: museEEG.AF8.linearSpectrum,
                    detailSpectrum: museEEG.AF8.detailLinearSpectrum
                ),
                XvEEGSensorPacket(
                    area: XvEEGScalpLocation.TP.rawValue,
                    index: 10,
                    spectrum: museEEG.TP10.linearSpectrum,
                    detailSpectrum: museEEG.TP10.detailLinearSpectrum
                )
            ]
        )
    }
    
    private func convert(musePPGStreams:MusePPGStreams) -> XvPPGStreams {
        return XvPPGStreams(
            bloodFlow: musePPGStreams.bloodFlow,
            resp: musePPGStreams.resp,
            respRateBpm: musePPGStreams.respRateBpm,
            respQuality: musePPGStreams.respQuality
        )
    }
    
    private func convert(musePPGHeartEvent:MusePPGHeartEvent) -> XvPPGHeartEvent {
        return XvPPGHeartEvent(
            bpm: musePPGHeartEvent.bpm,
            sdnn: musePPGHeartEvent.sdnn,
            beatStrength: musePPGHeartEvent.pulseStrength,
            hrvBaseline: musePPGHeartEvent.hrvBaseline,
            rmssdMs: musePPGHeartEvent.rmssdMs,
            hrvIndex: musePPGHeartEvent.hrvIndex
        )
    }

    ///Sends the HRV engine's reading to the delegate when there is a new one (27 Dec 2026). On the processing queue.
    private func deliverNewHRVReading(from ppg: MusePPG) {
        guard let reading = ppg.takeNewHRVReading() else { return }
        delegate?.didReceive(hrvReading: XvHRVReading(
            rmssdMs: reading.rmssdMs,
            state: reading.state,
            pairs: reading.pairs,
            update: reading.update
        ))
    }
    
    private func convert(museAccelPacket:MuseAccelPacket) -> XvAccelPacket {
        return XvAccelPacket(
            x: museAccelPacket.x,
            y: museAccelPacket.y,
            z: museAccelPacket.z,
            movement: museAccelPacket.movement,
            gyroX: museAccelPacket.gyroX, //the gyroscope too (18 Oct 2026, additive)
            gyroY: museAccelPacket.gyroY,
            gyroZ: museAccelPacket.gyroZ
        )
    }

}

extension XvMuse: FFTManagerDelegate {}

//MARK: - State tuning parameter descriptors

/* Descriptor for one runtime-tunable state-detection parameter. The app's tuning panel
 renders itself from `XvEEGStateTuningParameter.all`, so adding a parameter here (plus its
 key in the matching setTuning switch) is all it takes to expose a new control.

 `group` drives panel sections: "gates", "med", "focus", "dreamy", "gamma", "quiet".
 Defaults MUST match the code defaults in EEGStateScorer / EEGStateAnalyzer / XvMuse —
 the app treats an untouched parameter as "leave the framework at its code default". */
public struct XvEEGStateTuningParameter {
    public let key: String
    public let label: String
    public let group: String
    public let defaultValue: Double
    public let minValue: Double
    public let maxValue: Double
    public let step: Double

    public init(_ key: String, _ label: String, _ group: String,
                _ defaultValue: Double, _ minValue: Double, _ maxValue: Double, _ step: Double) {
        self.key = key
        self.label = label
        self.group = group
        self.defaultValue = defaultValue
        self.minValue = minValue
        self.maxValue = maxValue
        self.step = step
    }

    public static let all: [XvEEGStateTuningParameter] = [

        //MARK: gates (analyzer-level)
        XvEEGStateTuningParameter("gates.cleanThreshold", "CLEAN GATE", "gates", 60.0, 0.0, 95.0, 5.0),
        XvEEGStateTuningParameter("gates.scoreSmoothing", "SCORE SMOOTH", "gates", 0.18, 0.02, 0.9, 0.01),
        XvEEGStateTuningParameter("gates.blockedFadeSmoothing", "BLOCKED FADE", "gates", 0.05, 0.01, 0.5, 0.01),
        XvEEGStateTuningParameter("gates.stabilityLowSD", "STEADY SD LO", "gates", 0.25, 0.05, 2.0, 0.05),
        XvEEGStateTuningParameter("gates.stabilityHighSD", "STEADY SD HI", "gates", 2.2, 0.3, 5.0, 0.05),

        //MARK: meditation
        XvEEGStateTuningParameter("med.alphaLeadLowDb", "αLEAD LO dB", "med", -2.0, -8.0, 4.0, 0.1),
        XvEEGStateTuningParameter("med.alphaLeadHighDb", "αLEAD HI dB", "med", 0.0, -4.0, 8.0, 0.1),
        XvEEGStateTuningParameter("med.alphaLeadSmoothing", "αLEAD SMOOTH", "med", 0.10, 0.02, 1.0, 0.01),
        XvEEGStateTuningParameter("med.earAlphaLeadLowDb", "EAR αLD LO dB", "med", 1.0, -4.0, 8.0, 0.1),
        XvEEGStateTuningParameter("med.earAlphaLeadHighDb", "EAR αLD HI dB", "med", 5.0, 0.0, 12.0, 0.1),
        XvEEGStateTuningParameter("med.tiltOffsetHz", "TILT CTR Hz", "med", -1.0, -6.0, 2.0, 0.1),
        XvEEGStateTuningParameter("med.tiltRadiusHz", "TILT RAD Hz", "med", 3.0, 0.5, 8.0, 0.1),
        XvEEGStateTuningParameter("med.organizedLowHz", "ORG LO Hz", "med", -0.8, -4.0, 2.0, 0.1),
        XvEEGStateTuningParameter("med.organizedHighHz", "ORG HI Hz", "med", 0.4, -2.0, 4.0, 0.1),
        XvEEGStateTuningParameter("med.supportCentroidWeight", "W CENTROID", "med", 0.35, 0.0, 1.0, 0.05),
        XvEEGStateTuningParameter("med.supportOrganizedWeight", "W ORGANIZED", "med", 0.35, 0.0, 1.0, 0.05),
        XvEEGStateTuningParameter("med.supportSteadyWeight", "W STEADY", "med", 0.30, 0.0, 1.0, 0.05),
        XvEEGStateTuningParameter("med.baseOffset", "BASE", "med", 0.55, 0.0, 1.0, 0.05),
        XvEEGStateTuningParameter("med.supportSpan", "SUPPORT SPAN", "med", 0.60, 0.0, 1.0, 0.05),

        //MARK: focus
        XvEEGStateTuningParameter("focus.tiltLowHz", "FAST TILT LO", "focus", -0.8, -4.0, 6.0, 0.1),
        XvEEGStateTuningParameter("focus.tiltHighHz", "FAST TILT HI", "focus", 1.2, -2.0, 8.0, 0.1),
        XvEEGStateTuningParameter("focus.calmTiltOffsetHz", "CALM CTR Hz", "focus", -1.5, -5.0, 3.0, 0.1),
        XvEEGStateTuningParameter("focus.calmTiltRadiusHz", "CALM RAD Hz", "focus", 1.4, 0.3, 6.0, 0.1),
        XvEEGStateTuningParameter("focus.broadLowHz", "BROAD LO Hz", "focus", -1.2, -4.0, 2.0, 0.1),
        XvEEGStateTuningParameter("focus.broadHighHz", "BROAD HI Hz", "focus", 0.0, -2.0, 4.0, 0.1),
        XvEEGStateTuningParameter("focus.notAlphaLedLowDb", "¬α LO dB", "focus", -1.0, -6.0, 4.0, 0.1),
        XvEEGStateTuningParameter("focus.notAlphaLedHighDb", "¬α HI dB", "focus", 1.0, -4.0, 6.0, 0.1),
        XvEEGStateTuningParameter("focus.supportBroadWeight", "W BROAD", "focus", 0.55, 0.0, 1.0, 0.05),
        XvEEGStateTuningParameter("focus.supportSteadyWeight", "W STEADY", "focus", 0.45, 0.0, 1.0, 0.05),
        XvEEGStateTuningParameter("focus.baseOffset", "BASE", "focus", 0.55, 0.0, 1.0, 0.05),
        XvEEGStateTuningParameter("focus.supportSpan", "SUPPORT SPAN", "focus", 0.45, 0.0, 1.0, 0.05),

        //MARK: dreamy
        XvEEGStateTuningParameter("dreamy.thetaLeadLowDb", "θLEAD LO dB", "dreamy", 0.0, -4.0, 6.0, 0.1),
        XvEEGStateTuningParameter("dreamy.thetaLeadHighDb", "θLEAD HI dB", "dreamy", 3.0, -2.0, 10.0, 0.1),
        XvEEGStateTuningParameter("dreamy.thetaLeadSmoothing", "θLEAD SMOOTH", "dreamy", 0.04, 0.01, 0.5, 0.01),
        XvEEGStateTuningParameter("dreamy.vsFastSmoothing", "VSFAST SMOOTH", "dreamy", 0.15, 0.01, 0.9, 0.01),
        XvEEGStateTuningParameter("dreamy.vsFastLowDb", "VSFAST LO dB", "dreamy", -1.0, -6.0, 4.0, 0.1),
        XvEEGStateTuningParameter("dreamy.vsFastHighDb", "VSFAST HI dB", "dreamy", 2.0, -2.0, 8.0, 0.1),
        XvEEGStateTuningParameter("dreamy.notFastOnsetHz", "¬FAST ON Hz", "dreamy", 0.5, -2.0, 4.0, 0.1),
        XvEEGStateTuningParameter("dreamy.notFastFullHz", "¬FAST FULL Hz", "dreamy", 2.0, 0.0, 6.0, 0.1),
        XvEEGStateTuningParameter("dreamy.prominenceLowDb", "RHYTHM LO dB", "dreamy", 4.0, 0.0, 12.0, 0.5),
        XvEEGStateTuningParameter("dreamy.prominenceHighDb", "RHYTHM HI dB", "dreamy", 7.0, 1.0, 16.0, 0.5),
        XvEEGStateTuningParameter("dreamy.gammaLowDb", "γCALM LO dB", "dreamy", 2.0, -4.0, 8.0, 0.1),
        XvEEGStateTuningParameter("dreamy.gammaHighDb", "γCALM HI dB", "dreamy", 4.0, -2.0, 12.0, 0.1),
        XvEEGStateTuningParameter("dreamy.calmLowEndLowDb", "LOWEND LO dB", "dreamy", -2.0, -8.0, 4.0, 0.1),
        XvEEGStateTuningParameter("dreamy.calmLowEndHighDb", "LOWEND HI dB", "dreamy", 2.0, -4.0, 8.0, 0.1),
        XvEEGStateTuningParameter("dreamy.baseOffset", "BASE", "dreamy", 0.50, 0.0, 1.0, 0.05),
        XvEEGStateTuningParameter("dreamy.supportSpan", "SUPPORT SPAN", "dreamy", 0.50, 0.0, 1.0, 0.05),
        XvEEGStateTuningParameter("dreamy.tensionDampOnset", "TENS DAMP ON", "dreamy", 30.0, 0.0, 80.0, 5.0),
        XvEEGStateTuningParameter("dreamy.tensionDampFull", "TENS DAMP FULL", "dreamy", 80.0, 20.0, 100.0, 5.0),
        XvEEGStateTuningParameter("dreamy.tensionDampFloor", "TENS DAMP FLR", "dreamy", 0.15, 0.0, 1.0, 0.05),

        //MARK: gamma focus
        XvEEGStateTuningParameter("gamma.lowDb", "γ LO dB", "gamma", 1.5, -6.0, 8.0, 0.1),
        XvEEGStateTuningParameter("gamma.highDb", "γ HI dB", "gamma", 4.5, -2.0, 14.0, 0.1),
        XvEEGStateTuningParameter("gamma.smoothing", "SMOOTH", "gamma", 0.10, 0.01, 0.9, 0.01),
        XvEEGStateTuningParameter("gamma.tensionGateOnset", "TENS GATE ON", "gamma", 30.0, 0.0, 90.0, 5.0),
        XvEEGStateTuningParameter("gamma.tensionGateFull", "TENS GATE FULL", "gamma", 70.0, 10.0, 100.0, 5.0),

        //MARK: quiet calibration anchors
        /* NOTE: code defaults are per-device (muse2 0.5/13.0, museS 1.5/10.5, athena -4.5/9.0).
         The descriptor defaults below are the legacy/muse2 anchors; an untouched control leaves
         the per-device calibration in place — it only overrides once the user adjusts it. */
        XvEEGStateTuningParameter("quiet.quietDb", "QUIET dB", "quiet", -0.5, -15.0, 15.0, 0.5),
        XvEEGStateTuningParameter("quiet.loudDb", "LOUD dB", "quiet", 2.5, -5.0, 30.0, 0.5),
    ]
}
