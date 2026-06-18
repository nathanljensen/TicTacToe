import SwiftUI
import AVFoundation

// MARK: - Sound Manager

final class SoundManager {
    static let shared = SoundManager()
    private let engine = AVAudioEngine()
    private var mixer: AVAudioMixerNode
    private(set) var isMuted: Bool = false
    private let sr: Double = 44100   // sample rate

    // Jazz sequencer state
    private var jazzTimer: Timer?
    private var step: Int = 0        // 0..31 (2 bars of 16 steps at 8th-note resolution)

    // ── Bossa nova, 76 BPM, key of F major ───────────────────────────
    // Each step = one 8th note = 60/76/2 ≈ 0.395 s
    // Chord progression: Fmaj7 → Gm7 → Am7 → Bbmaj7 (4 beats each = 8 steps each)
    // Voiced in mid register so they blend warmly

    // Fmaj7: F3 A3 C4 E4   Gm7: G3 Bb3 D4 F4   Am7: A3 C4 E4 G4   Bbmaj7: Bb3 D4 F4 A4
    private let chordVoicings: [[Float]] = [
        [174.61, 220.00, 261.63, 329.63],   // Fmaj7
        [196.00, 233.08, 293.66, 349.23],   // Gm7
        [220.00, 261.63, 329.63, 392.00],   // Am7
        [233.08, 293.66, 349.23, 440.00],   // Bbmaj7
    ]

    // Walking bass: roots + passing tones, one per 8th note (32 steps = 2 bars)
    // Octave 2 — warm, not boomy
    private let bassSequence: [Float] = [
        174.61, 185.00, 196.00, 207.65,   // F2 F#2 G2 G#2  (bar 1 beat 1-2)
        220.00, 207.65, 196.00, 185.00,   // A2 Ab2 G2 F#2
        174.61, 164.81, 155.56, 146.83,   // F2 E2 Eb2 D2   (bar 1 beat 3-4)
        155.56, 164.81, 174.61, 185.00,   // Eb2 E2 F2 F#2
        196.00, 207.65, 220.00, 233.08,   // G2 G#2 A2 Bb2  (bar 2 beat 1-2)
        246.94, 233.08, 220.00, 207.65,   // B2 Bb2 A2 Ab2
        196.00, 185.00, 174.61, 185.00,   // G2 F#2 F2 F#2  (bar 2 beat 3-4)
        196.00, 207.65, 220.00, 196.00,   // G2 Ab2 A2 G2
    ]

    // Melody: F major pentatonic + 6th + 7th, very sparse (nil = rest)
    // Played in octave 4-5, soft and floaty
    private let melodySequence: [Float?] = [
        349.23, nil, nil, nil,    // F4 — land on the 1
        nil,   392.00, nil, nil,  // G4
        nil,   nil, 440.00, nil,  // A4
        nil,   nil, nil, 523.25,  // C5 — peak
        493.88, nil, nil, nil,    // B4 (maj7, colour note)
        nil,   440.00, nil, nil,  // A4
        nil,   nil, 392.00, nil,  // G4
        349.23, nil, nil, nil,    // F4 — resolve
    ]

    private init() {
        mixer = engine.mainMixerNode
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.ambient, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
            try engine.start()
        } catch {
            print("SoundManager: audio setup failed — \(error)")
        }
    }

    // MARK: - Additive synthesis core
    // Builds a buffer by summing harmonic partials — gives warmth & instrument colour

    private func makeBuffer(
        frequency: Float,
        duration: Double,
        volume: Float,
        attack: Double,
        release: Double,
        // partials: [(relative_freq_multiplier, amplitude_weight)]
        partials: [(Float, Float)] = [(1.0, 1.0)],
        vibrato: Bool = false
    ) -> AVAudioPCMBuffer? {
        guard frequency > 0, duration > 0 else { return nil }
        let frameCount = AVAudioFrameCount(sr * duration)
        guard frameCount > 0,
              let fmt = AVAudioFormat(standardFormatWithSampleRate: sr, channels: 1),
              let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: frameCount),
              let data = buf.floatChannelData?.pointee else { return nil }
        buf.frameLength = frameCount
        let atkF  = Int(sr * attack)
        let relF  = Int(sr * release)
        let relStart = max(0, Int(frameCount) - relF)
        let partialSum = partials.reduce(0) { $0 + $1.1 }

        for i in 0..<Int(frameCount) {
            let t = Float(i) / Float(sr)
            // Subtle vibrato on melody (±3 Hz @ 5 Hz rate, kicks in after 0.08 s)
            let vib: Float = vibrato && t > 0.08 ?
                1.0 + 0.003 * sin(2 * Float.pi * 5.0 * t) : 1.0
            var sample: Float = 0
            for (mult, amp) in partials {
                sample += amp * sin(2.0 * Float.pi * frequency * mult * vib * t)
            }
            sample /= partialSum   // normalise
            // Envelope
            var env: Float = volume
            if i < atkF        { env = volume * Float(i) / Float(max(1, atkF)) }
            else if i > relStart { env = volume * Float(Int(frameCount) - i) / Float(max(1, relF)) }
            data[i] = sample * env
        }
        return buf
    }

    private func play(
        frequency: Float,
        duration: Double,
        volume: Float,
        attack: Double = 0.02,
        release: Double = 0.18,
        partials: [(Float, Float)] = [(1.0, 1.0)],
        vibrato: Bool = false,
        delay: Double = 0
    ) {
        guard engine.isRunning else { return }
        let work = {
            guard let buf = self.makeBuffer(
                frequency: frequency, duration: duration, volume: volume,
                attack: attack, release: release,
                partials: partials, vibrato: vibrato) else { return }
            let player = AVAudioPlayerNode()
            self.engine.attach(player)
            self.engine.connect(player, to: self.mixer, format: buf.format)
            player.scheduleBuffer(buf) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    self.engine.detach(player)
                }
            }
            player.play()
        }
        if delay > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { work() }
        } else {
            work()
        }
    }

    // MARK: - Instrument voices

    // Upright bass: strong fundamental, 2nd harmonic for body, gentle 3rd
    private func playBass(_ freq: Float, duration: Double) {
        play(frequency: freq, duration: duration, volume: 0.30,
             attack: 0.018, release: 0.12,
             partials: [(1.0, 1.0), (2.0, 0.45), (3.0, 0.15)])
    }

    // Piano-style chord note: clear fundamental + octave shimmer + 5th
    private func playPiano(_ freq: Float, duration: Double, volume: Float, delay: Double = 0) {
        play(frequency: freq, duration: duration, volume: volume,
             attack: 0.012, release: 0.35,
             partials: [(1.0, 1.0), (2.0, 0.30), (3.0, 0.12), (4.0, 0.06)],
             delay: delay)
    }

    // Mellow flute/vibes melody: near-pure sine with gentle 2nd, vibrato
    private func playMelody(_ freq: Float, duration: Double) {
        play(frequency: freq, duration: duration, volume: 0.18,
             attack: 0.035, release: 0.28,
             partials: [(1.0, 1.0), (2.0, 0.18), (3.0, 0.06)],
             vibrato: true)
    }

    // MARK: - SFX (unchanged)

    func playPlace() {
        guard !isMuted else { return }
        play(frequency: 780, duration: 0.07, volume: 0.28, attack: 0.002, release: 0.04)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            self.play(frequency: 920, duration: 0.06, volume: 0.18, attack: 0.002, release: 0.04)
        }
    }

    func playWin() {
        guard !isMuted else { return }
        for (i, freq) in [Float(523), 659, 784].enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(i) * 0.18) {
                self.play(frequency: freq, duration: 0.22, volume: 0.38, attack: 0.01, release: 0.12)
            }
        }
    }

    func playDraw() {
        guard !isMuted else { return }
        for (i, freq) in [Float(440), 370, 311, 262].enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(i) * 0.22) {
                self.play(frequency: freq, duration: 0.26, volume: 0.32, attack: 0.01, release: 0.14)
            }
        }
    }

    func playErase() {
        guard !isMuted else { return }
        for (i, freq) in [Float(320), 280, 240].enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(i) * 0.07) {
                self.play(frequency: freq, duration: 0.10, volume: 0.20, attack: 0.005, release: 0.07)
            }
        }
    }

    func playScratch() {
        guard !isMuted else { return }
        for i in 0..<3 {
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(i) * 0.07) {
                self.play(frequency: Float.random(in: 1200...1600), duration: 0.05,
                          volume: 0.22, attack: 0.001, release: 0.03)
            }
        }
    }

    // MARK: - Jazz sequencer
    // 76 BPM bossa nova — one 8th note every 0.395 s
    // 32-step loop = 2 bars of 4/4

    func startJazz() {
        stopJazz()
        step = 0
        // Slight delay so first note doesn't cut off app launch
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            self.jazzStep()
            self.jazzTimer = Timer.scheduledTimer(withTimeInterval: 0.395, repeats: true) { [weak self] _ in
                self?.jazzStep()
            }
        }
    }

    func stopJazz() { jazzTimer?.invalidate(); jazzTimer = nil }

    func setMuted(_ muted: Bool) {
        isMuted = muted
        mixer.outputVolume = muted ? 0.0 : 1.0
    }

    private func jazzStep() {
        let s = step % 32

        // Bass — every 8th note, slight humanise timing
        let bassFreq = bassSequence[s % bassSequence.count]
        let humanise = Double.random(in: -0.008...0.008)
        playBass(bassFreq, duration: 0.36 + humanise)

        // Piano chord — sustained, voiced from bottom up with tiny strumming delay
        // Change chord every 8 steps (one bar)
        let chordIdx = (s / 8) % chordVoicings.count
        let chord = chordVoicings[chordIdx]
        // Only re-trigger chord on beat 1 and beat 3 of each bar (steps 0,4,8,12,16,20,24,28)
        if s % 4 == 0 {
            for (noteIdx, noteFreq) in chord.enumerated() {
                let strumDelay = Double(noteIdx) * 0.018 + Double.random(in: 0...0.008)
                playPiano(noteFreq, duration: 1.55, volume: 0.085, delay: strumDelay)
            }
        }

        // Melody — sparse, only on marked steps, with swing feel
        if let melFreq = melodySequence[s % melodySequence.count] {
            // Swing: push odd 8th notes slightly late
            let swing = (s % 2 == 1) ? Double.random(in: 0.04...0.07) : 0.0
            DispatchQueue.main.asyncAfter(deadline: .now() + swing) {
                self.playMelody(melFreq, duration: 0.55)
            }
        }

        step += 1
    }
}

// MARK: - Game Logic

enum Player {
    case x, o
    var label: String { self == .x ? "X" : "O" }
    var color: Color { self == .x ? Color(red: 0.96, green: 0.89, blue: 0.63) : Color(red: 0.66, green: 0.85, blue: 0.92) }
}

struct GameState {
    var board: [Player?] = Array(repeating: nil, count: 9)
    var currentPlayer: Player = .x
    var winner: Player? = nil
    var winningLine: Set<Int> = []
    var isDraw: Bool = false
    var scoresX: Int = 0
    var scoresO: Int = 0
    var scoresDraw: Int = 0

    // Tracks who went first this round so we can rotate correctly next round
    var roundStarter: Player = .x

    static let winPatterns: [[Int]] = [
        [0,1,2],[3,4,5],[6,7,8],
        [0,3,6],[1,4,7],[2,5,8],
        [0,4,8],[2,4,6]
    ]

    var isOver: Bool { winner != nil || isDraw }

    mutating func tap(_ index: Int) {
        guard board[index] == nil, !isOver else { return }
        board[index] = currentPlayer
        if let line = Self.winPatterns.first(where: { $0.allSatisfy { board[$0] == currentPlayer } }) {
            winner = currentPlayer
            winningLine = Set(line)
            if currentPlayer == .x { scoresX += 1 } else { scoresO += 1 }
        } else if board.allSatisfy({ $0 != nil }) {
            isDraw = true
            scoresDraw += 1
        } else {
            currentPlayer = currentPlayer == .x ? .o : .x
        }
    }

    // Called after each completed round (win or draw) — works out who starts next
    mutating func nextRound() {
        let nextStarter: Player
        if let w = winner {
            // Loser goes first — the one who didn't win
            nextStarter = (w == .x) ? .o : .x
        } else {
            // Draw — alternate from whoever started this round
            nextStarter = (roundStarter == .x) ? .o : .x
        }
        board = Array(repeating: nil, count: 9)
        winner = nil
        winningLine = []
        isDraw = false
        currentPlayer = nextStarter
        roundStarter = nextStarter
    }

    // Manual new game — just alternate the starter
    mutating func reset() {
        let nextStarter: Player = (roundStarter == .x) ? .o : .x
        board = Array(repeating: nil, count: 9)
        winner = nil
        winningLine = []
        isDraw = false
        currentPlayer = nextStarter
        roundStarter = nextStarter
    }

    mutating func resetScores() {
        scoresX = 0
        scoresO = 0
        scoresDraw = 0
        // Reset starter back to X when wiping the slate clean
        currentPlayer = .x
        roundStarter = .x
        board = Array(repeating: nil, count: 9)
        winner = nil
        winningLine = []
        isDraw = false
    }
}

// MARK: - Chalkboard Grid

struct ChalkLine: Shape {
    var from: CGPoint
    var to: CGPoint
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: from)
        p.addLine(to: to)
        return p
    }
}

struct ChalkboardGrid: View {
    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width; let h = geo.size.height
            let t1x = w / 3; let t2x = w * 2 / 3
            let t1y = h / 3; let t2y = h * 2 / 3
            let pad: CGFloat = 12
            ZStack {
                chalkLine(from: CGPoint(x: t1x, y: pad), to: CGPoint(x: t1x, y: h - pad))
                chalkLine(from: CGPoint(x: t2x, y: pad), to: CGPoint(x: t2x, y: h - pad))
                chalkLine(from: CGPoint(x: pad, y: t1y), to: CGPoint(x: w - pad, y: t1y))
                chalkLine(from: CGPoint(x: pad, y: t2y), to: CGPoint(x: w - pad, y: t2y))
            }
        }
    }
    func chalkLine(from: CGPoint, to: CGPoint) -> some View {
        ZStack {
            ChalkLine(from: from, to: to).stroke(Color.white.opacity(0.08), lineWidth: 8)
            ChalkLine(from: from, to: to).stroke(Color.white.opacity(0.12), lineWidth: 5)
            ChalkLine(from: from, to: to).stroke(Color.white.opacity(0.55), lineWidth: 2.5)
                .shadow(color: .white.opacity(0.2), radius: 1)
        }
    }
}

// MARK: - Scratch Marks

struct ScratchMarkData: Identifiable {
    let id = UUID()
    let startFrac: CGPoint
    let angleDeg: Double
    let lengthFrac: CGFloat
    let delay: Double
}

struct ScratchMarksView: View {
    let onDone: () -> Void
    @State private var visibleCount: Int = 0

    let marks: [ScratchMarkData] = [
        ScratchMarkData(startFrac: CGPoint(x: 0.20, y: 0.25), angleDeg: 52, lengthFrac: 0.22, delay: 0.00),
        ScratchMarkData(startFrac: CGPoint(x: 0.23, y: 0.29), angleDeg: 50, lengthFrac: 0.18, delay: 0.06),
        ScratchMarkData(startFrac: CGPoint(x: 0.26, y: 0.24), angleDeg: 54, lengthFrac: 0.20, delay: 0.12),
        ScratchMarkData(startFrac: CGPoint(x: 0.29, y: 0.28), angleDeg: 51, lengthFrac: 0.17, delay: 0.18),
        ScratchMarkData(startFrac: CGPoint(x: 0.50, y: 0.43), angleDeg: 48, lengthFrac: 0.25, delay: 0.50),
        ScratchMarkData(startFrac: CGPoint(x: 0.53, y: 0.47), angleDeg: 50, lengthFrac: 0.21, delay: 0.56),
        ScratchMarkData(startFrac: CGPoint(x: 0.56, y: 0.42), angleDeg: 47, lengthFrac: 0.23, delay: 0.62),
        ScratchMarkData(startFrac: CGPoint(x: 0.28, y: 0.62), angleDeg: 55, lengthFrac: 0.20, delay: 1.00),
        ScratchMarkData(startFrac: CGPoint(x: 0.31, y: 0.66), angleDeg: 53, lengthFrac: 0.18, delay: 1.06),
        ScratchMarkData(startFrac: CGPoint(x: 0.34, y: 0.61), angleDeg: 56, lengthFrac: 0.19, delay: 1.12),
        ScratchMarkData(startFrac: CGPoint(x: 0.58, y: 0.72), angleDeg: 49, lengthFrac: 0.24, delay: 1.50),
        ScratchMarkData(startFrac: CGPoint(x: 0.61, y: 0.76), angleDeg: 51, lengthFrac: 0.20, delay: 1.56),
        ScratchMarkData(startFrac: CGPoint(x: 0.64, y: 0.71), angleDeg: 50, lengthFrac: 0.22, delay: 1.62),
    ]

    var body: some View {
        GeometryReader { geo in
            Canvas { context, size in
                for i in 0..<min(visibleCount, marks.count) {
                    let m = marks[i]
                    let sx = m.startFrac.x * size.width
                    let sy = m.startFrac.y * size.height
                    let len = m.lengthFrac * size.width
                    let rad = m.angleDeg * .pi / 180
                    let ex = sx + cos(rad) * len
                    let ey = sy + sin(rad) * len
                    var path = Path()
                    path.move(to: CGPoint(x: sx, y: sy))
                    path.addLine(to: CGPoint(x: ex, y: ey))
                    context.stroke(path, with: .color(.white.opacity(0.8)),
                                   style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                    context.stroke(path, with: .color(.white.opacity(0.18)),
                                   style: StrokeStyle(lineWidth: 7, lineCap: .round))
                }
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .onAppear {
            for i in 0..<marks.count {
                DispatchQueue.main.asyncAfter(deadline: .now() + marks[i].delay) {
                    visibleCount = i + 1
                }
            }
            let lastDelay = (marks.last?.delay ?? 0) + 1.2
            DispatchQueue.main.asyncAfter(deadline: .now() + lastDelay) { onDone() }
        }
    }
}

// MARK: - Cartoon Cat (vector-drawn, Garfield-inspired)

struct CartoonCatView: View {
    var isScratching: Bool
    @State private var legPhase: Bool = false

    var body: some View {
        ZStack {
            // Tail
            TailShape(isScratching: isScratching)
                .fill(Color(red: 0.91, green: 0.50, blue: 0.10))
                .frame(width: 120, height: 120)
                .offset(x: 44, y: 10)

            // Body
            Ellipse()
                .fill(Color(red: 0.91, green: 0.50, blue: 0.10))
                .frame(width: 90, height: 72)
                .offset(x: 0, y: 30)

            // Belly
            Ellipse()
                .fill(Color(red: 0.97, green: 0.88, blue: 0.74))
                .frame(width: 54, height: 46)
                .offset(x: -2, y: 34)

            // Stripes on back
            ForEach([(-18, -8), (0, -6), (18, -8)], id: \.0) { (xOff, yOff) in
                RoundedRectangle(cornerRadius: 2)
                    .fill(Color(red: 0.70, green: 0.34, blue: 0.04))
                    .frame(width: 5, height: 18)
                    .rotationEffect(.degrees(Double(xOff) * 0.8))
                    .offset(x: CGFloat(xOff), y: CGFloat(yOff) + 22)
            }

            // Back legs
            Group {
                RoundedRectangle(cornerRadius: 6)
                    .fill(Color(red: 0.91, green: 0.50, blue: 0.10))
                    .frame(width: 18, height: 28)
                    .offset(x: legPhase ? -28 : -32, y: 58)
                RoundedRectangle(cornerRadius: 6)
                    .fill(Color(red: 0.91, green: 0.50, blue: 0.10))
                    .frame(width: 18, height: 28)
                    .offset(x: legPhase ? 24 : 28, y: 58)
            }

            // Front legs
            Group {
                RoundedRectangle(cornerRadius: 6)
                    .fill(Color(red: 0.83, green: 0.44, blue: 0.08))
                    .frame(width: 16, height: isScratching ? 34 : 24)
                    .rotationEffect(.degrees(isScratching ? -40 : 0))
                    .offset(x: isScratching ? -42 : legPhase ? -18 : -22, y: isScratching ? 20 : 56)
                RoundedRectangle(cornerRadius: 6)
                    .fill(Color(red: 0.83, green: 0.44, blue: 0.08))
                    .frame(width: 16, height: 24)
                    .offset(x: legPhase ? 16 : 20, y: 56)
            }

            // Head
            Ellipse()
                .fill(Color(red: 0.91, green: 0.50, blue: 0.10))
                .frame(width: 78, height: 70)
                .offset(x: -2, y: -16)

            // Ears
            Group {
                TriangleShape()
                    .fill(Color(red: 0.91, green: 0.50, blue: 0.10))
                    .frame(width: 22, height: 22)
                    .offset(x: -26, y: -46)
                TriangleShape()
                    .fill(Color(red: 0.91, green: 0.50, blue: 0.10))
                    .frame(width: 22, height: 22)
                    .offset(x: 22, y: -46)
                // Inner ear pink
                TriangleShape()
                    .fill(Color(red: 0.97, green: 0.72, blue: 0.68))
                    .frame(width: 13, height: 13)
                    .offset(x: -26, y: -43)
                TriangleShape()
                    .fill(Color(red: 0.97, green: 0.72, blue: 0.68))
                    .frame(width: 13, height: 13)
                    .offset(x: 22, y: -43)
            }

            // Forehead stripes
            ForEach([(-10, 0), (0, 0), (10, 0)], id: \.0) { (x, _) in
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(Color(red: 0.70, green: 0.34, blue: 0.04))
                    .frame(width: 4, height: 10)
                    .offset(x: CGFloat(x), y: -32)
            }

            // Muzzle
            Ellipse()
                .fill(Color(red: 0.97, green: 0.88, blue: 0.74))
                .frame(width: 40, height: 26)
                .offset(x: -2, y: -8)

            // Nose
            TriangleShape()
                .fill(Color(red: 0.85, green: 0.35, blue: 0.35))
                .frame(width: 10, height: 7)
                .offset(x: -2, y: -14)

            // Mouth
            Path { p in
                p.move(to: CGPoint(x: 0, y: 0))
                p.addQuadCurve(to: CGPoint(x: -12, y: 6), control: CGPoint(x: -6, y: 4))
                p.move(to: CGPoint(x: 0, y: 0))
                p.addQuadCurve(to: CGPoint(x: 12, y: 6), control: CGPoint(x: 6, y: 4))
            }
            .stroke(Color(red: 0.25, green: 0.10, blue: 0.05), lineWidth: 2)
            .frame(width: 30, height: 14)
            .offset(x: -2, y: -5)

            // Eyes — heavy-lidded Garfield style
            Group {
                // Left eye white
                Ellipse()
                    .fill(Color.white)
                    .frame(width: 18, height: 14)
                    .offset(x: -16, y: -20)
                // Left pupil
                Ellipse()
                    .fill(Color(red: 0.15, green: 0.08, blue: 0.02))
                    .frame(width: 9, height: 9)
                    .offset(x: -16, y: -20)
                // Left heavy lid
                Rectangle()
                    .fill(Color(red: 0.91, green: 0.50, blue: 0.10))
                    .frame(width: 20, height: 8)
                    .offset(x: -16, y: -24)

                // Right eye white
                Ellipse()
                    .fill(Color.white)
                    .frame(width: 18, height: 14)
                    .offset(x: 12, y: -20)
                // Right pupil
                Ellipse()
                    .fill(Color(red: 0.15, green: 0.08, blue: 0.02))
                    .frame(width: 9, height: 9)
                    .offset(x: 12, y: -20)
                // Right heavy lid
                Rectangle()
                    .fill(Color(red: 0.91, green: 0.50, blue: 0.10))
                    .frame(width: 20, height: 8)
                    .offset(x: 12, y: -24)
            }

            // Whiskers
            Group {
                ForEach([-1, 0, 1], id: \.self) { i in
                    // Left whiskers
                    Path { p in
                        p.move(to: .zero)
                        p.addLine(to: CGPoint(x: -38, y: CGFloat(i) * 7))
                    }
                    .stroke(Color(red: 0.95, green: 0.92, blue: 0.85), lineWidth: 1.2)
                    .offset(x: -20, y: CGFloat(i == 0 ? -8 : (i == -1 ? -12 : -4)))

                    // Right whiskers
                    Path { p in
                        p.move(to: .zero)
                        p.addLine(to: CGPoint(x: 38, y: CGFloat(i) * 7))
                    }
                    .stroke(Color(red: 0.95, green: 0.92, blue: 0.85), lineWidth: 1.2)
                    .offset(x: 16, y: CGFloat(i == 0 ? -8 : (i == -1 ? -12 : -4)))
                }
            }
        }
        .frame(width: 140, height: 150)
        .onAppear {
            guard !isScratching else { return }
            animateLegs()
        }
    }

    func animateLegs() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            withAnimation(.easeInOut(duration: 0.2)) { legPhase.toggle() }
            animateLegs()
        }
    }
}

struct TriangleShape: Shape {
    func path(in rect: CGRect) -> Path {
        Path { p in
            p.move(to: CGPoint(x: rect.midX, y: rect.minY))
            p.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
            p.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
            p.closeSubpath()
        }
    }
}

struct TailShape: Shape {
    var isScratching: Bool
    func path(in rect: CGRect) -> Path {
        Path { p in
            p.move(to: CGPoint(x: rect.minX + 10, y: rect.maxY - 20))
            if isScratching {
                p.addQuadCurve(to: CGPoint(x: rect.maxX - 10, y: rect.minY + 20),
                               control: CGPoint(x: rect.maxX, y: rect.maxY))
            } else {
                p.addQuadCurve(to: CGPoint(x: rect.maxX - 10, y: rect.midY),
                               control: CGPoint(x: rect.maxX, y: rect.minY + 10))
            }
        }
    }
}

// MARK: - Fireworks

struct FireworkParticle: Identifiable {
    let id = UUID()
    let x: CGFloat
    let y: CGFloat
    let angle: Double
    let speed: CGFloat
    let color: Color
    let size: CGFloat
}

struct FireworksView: View {
    let winner: Player
    @State private var bursts: [[FireworkParticle]] = []
    @State private var opacities: [Double] = []

    let colors: [Color] = [
        .yellow, .orange, Color(red: 1, green: 0.3, blue: 0.3),
        Color(red: 0.3, green: 0.9, blue: 1), .white,
        Color(red: 1, green: 0.8, blue: 0.2), Color(red: 0.6, green: 1, blue: 0.4)
    ]

    var body: some View {
        GeometryReader { geo in
            ZStack {
                ForEach(Array(bursts.enumerated()), id: \.offset) { bIdx, burst in
                    ForEach(burst) { p in
                        Circle()
                            .fill(p.color)
                            .frame(width: p.size, height: p.size)
                            .position(x: p.x + cos(p.angle) * p.speed,
                                      y: p.y + sin(p.angle) * p.speed)
                            .opacity(bIdx < opacities.count ? opacities[bIdx] : 1)
                    }
                }

                // Winner announcement
                VStack(spacing: 8) {
                    Text("\(winner.label) Wins!")
                        .font(.system(size: 52, weight: .bold, design: .rounded))
                        .foregroundColor(winner.color)
                        .shadow(color: .black.opacity(0.5), radius: 4, x: 2, y: 2)
                    Text("🎉")
                        .font(.system(size: 36))
                }
                .offset(y: -40)
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .onAppear { launchFireworks() }
    }

    func makeBurst(in size: CGSize) -> [FireworkParticle] {
        let cx = CGFloat.random(in: size.width * 0.2...size.width * 0.8)
        let cy = CGFloat.random(in: size.height * 0.15...size.height * 0.55)
        let count = Int.random(in: 18...28)
        return (0..<count).map { i in
            FireworkParticle(
                x: cx, y: cy,
                angle: Double(i) / Double(count) * .pi * 2 + Double.random(in: -0.2...0.2),
                speed: CGFloat.random(in: 55...130),
                color: colors.randomElement()!,
                size: CGFloat.random(in: 5...11)
            )
        }
    }

    func launchFireworks() {
        // Fire 6 bursts staggered over 1.6 seconds
        for i in 0..<6 {
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(i) * 0.28) {
                let geo = UIScreen.main.bounds.size
                let burst = makeBurst(in: geo)
                bursts.append(burst)
                opacities.append(1.0)
                let idx = bursts.count - 1
                withAnimation(.easeOut(duration: 0.9)) {
                    if idx < opacities.count { opacities[idx] = 0 }
                }
            }
        }
    }
}

// MARK: - Cat Walk Scene

struct CatWalkOverlay: View {
    let screenWidth: CGFloat
    let screenHeight: CGFloat
    let onDone: () -> Void

    @State private var catX: CGFloat = -200
    @State private var isScratching: Bool = false
    @State private var showScratches: Bool = false
    @State private var phase: Int = 0

    let stops: [CGFloat] = [0.28, 0.55, 0.78]

    var body: some View {
        ZStack {
            if showScratches {
                ScratchMarksView(onDone: onDone)
            }
            CartoonCatView(isScratching: isScratching)
                .offset(x: catX - screenWidth / 2,
                        y: screenHeight * 0.08)
        }
        .onAppear { advance() }
    }

    func advance() {
        guard phase < stops.count else {
            withAnimation(.linear(duration: 1.0)) { catX = screenWidth + 200 }
            return
        }
        let target = stops[phase] * screenWidth
        let dist = abs(target - catX)
        let dur = Double(dist) / 100.0
        withAnimation(.linear(duration: dur)) { catX = target }
        DispatchQueue.main.asyncAfter(deadline: .now() + dur) {
            isScratching = true
            SoundManager.shared.playScratch()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { showScratches = true }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.65) {
                isScratching = false
                phase += 1
                advance()
            }
        }
    }
}

// MARK: - Cell View

struct CellView: View {
    let player: Player?
    let isWinner: Bool
    let onTap: () -> Void

    var body: some View {
        Rectangle()
            .fill(isWinner ? Color.white.opacity(0.08) : Color.clear)
            .contentShape(Rectangle())
            .overlay(Group {
                if let p = player {
                    Text(p.label)
                        .font(.system(size: 72, weight: .light))
                        .foregroundColor(p.color)
                        .shadow(color: p.color.opacity(0.4), radius: 6)
                        .transition(.scale(scale: 0.4).combined(with: .opacity))
                }
            })
            .onTapGesture {
                SoundManager.shared.playPlace()
                onTap()
            }
            .animation(.spring(response: 0.3, dampingFraction: 0.6), value: player != nil)
    }
}

// MARK: - Top Bar

struct TopBar: View {
    let state: GameState
    let onNewGame: () -> Void
    let onResetScores: () -> Void

    var statusText: String {
        if let w = state.winner { return "\(w.label) wins!" }
        if state.isDraw { return "Cat's game!" }
        return "\(state.currentPlayer.label)'s turn"
    }

    var body: some View {
        HStack(alignment: .center) {
            HStack(spacing: 14) {
                scoreItem("X", value: state.scoresX, color: Player.x.color)
                scoreItem("draws", value: state.scoresDraw, color: .white.opacity(0.65))
                scoreItem("O", value: state.scoresO, color: Player.o.color)
            }
            Spacer()
            Text(statusText)
                .font(.system(size: 14, weight: .regular))
                .foregroundColor(.white.opacity(0.85))
                .tracking(1)
                .minimumScaleFactor(0.7)
            Spacer()
            VStack(alignment: .trailing, spacing: 7) {
                chalkBtn("new game", action: {
                    SoundManager.shared.playErase()
                    onNewGame()
                })
                chalkBtn("reset scores", action: {
                    SoundManager.shared.playErase()
                    onResetScores()
                })
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 12)
        .padding(.bottom, 8)
    }

    func scoreItem(_ label: String, value: Int, color: Color) -> some View {
        VStack(spacing: 1) {
            Text(label).font(.system(size: 10)).foregroundColor(.white.opacity(0.5)).tracking(1)
            Text("\(value)").font(.system(size: 21, weight: .light)).foregroundColor(color)
        }
    }

    func chalkBtn(_ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 10)).foregroundColor(.white.opacity(0.5)).tracking(1.5)
                .overlay(Rectangle().frame(height: 0.5).foregroundColor(.white.opacity(0.25)).offset(y: 7), alignment: .bottom)
        }
    }
}

// MARK: - Board View

struct BoardView: View {
    @Binding var state: GameState
    var body: some View {
        GeometryReader { geo in
            ZStack {
                ChalkboardGrid()
                let cols = [GridItem(.flexible(), spacing: 0),
                            GridItem(.flexible(), spacing: 0),
                            GridItem(.flexible(), spacing: 0)]
                LazyVGrid(columns: cols, spacing: 0) {
                    ForEach(0..<9, id: \.self) { i in
                        CellView(player: state.board[i], isWinner: state.winningLine.contains(i)) {
                            state.tap(i)
                        }
                        .frame(width: geo.size.width / 3, height: geo.size.height / 3)
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height)
            }
        }
    }
}

// MARK: - Chalk Dust

struct ChalkDust: View {
    var body: some View {
        ZStack {
            Ellipse().fill(Color.white.opacity(0.04)).frame(width: 80, height: 28)
                .rotationEffect(.degrees(-8)).offset(x: -100, y: -10)
            Ellipse().fill(Color.white.opacity(0.04)).frame(width: 50, height: 18)
                .rotationEffect(.degrees(5)).offset(x: 110, y: -5)
            Ellipse().fill(Color.white.opacity(0.04)).frame(width: 100, height: 16)
                .rotationEffect(.degrees(3)).offset(x: -60, y: 200)
        }
        .allowsHitTesting(false)
    }
}

// MARK: - Main Content View

struct ContentView: View {
    @State private var state = GameState()
    @State private var showCat = false
    @State private var showFireworks = false
    @State private var screenW: CGFloat = 390
    @State private var screenH: CGFloat = 844
    @State private var isMuted: Bool = false

    var body: some View {
        ZStack {
            Color(red: 0.176, green: 0.290, blue: 0.176).ignoresSafeArea()

            Canvas { ctx, size in
                var y: CGFloat = 0
                while y < size.height {
                    var p = Path()
                    p.move(to: CGPoint(x: 0, y: y))
                    p.addLine(to: CGPoint(x: size.width, y: y))
                    ctx.stroke(p, with: .color(.white.opacity(0.012)), lineWidth: 1)
                    y += 4
                }
            }
            .ignoresSafeArea().allowsHitTesting(false)

            ChalkDust()

            GeometryReader { geo in
                Color.clear
                    .onAppear { screenW = geo.size.width; screenH = geo.size.height }
                    .onChange(of: geo.size) { screenW = $0.width; screenH = $0.height }
            }.ignoresSafeArea()

            VStack(spacing: 0) {
                TopBar(
                    state: state,
                    onNewGame: { state.reset() },
                    onResetScores: { state.resetScores() }
                )
                BoardView(state: $state).padding(10)
            }

            // Mute button — bottom trailing corner
            VStack {
                Spacer()
                HStack {
                    Spacer()
                    Button(action: {
                        isMuted.toggle()
                        SoundManager.shared.setMuted(isMuted)
                    }) {
                        Text(isMuted ? "♪ off" : "♪ on")
                            .font(.system(size: 11))
                            .foregroundColor(.white.opacity(isMuted ? 0.3 : 0.55))
                            .tracking(1.5)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .overlay(
                                RoundedRectangle(cornerRadius: 4)
                                    .stroke(Color.white.opacity(isMuted ? 0.15 : 0.25), lineWidth: 0.5)
                            )
                    }
                    .padding(.trailing, 14)
                    .padding(.bottom, 14)
                }
            }

            if showCat {
                Color.black.opacity(0.12).ignoresSafeArea()
                CatWalkOverlay(screenWidth: screenW, screenHeight: screenH) {
                    withAnimation { showCat = false }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { state.nextRound() }
                }
            }

            if showFireworks, let winner = state.winner {
                FireworksView(winner: winner)
            }
        }
        .onAppear { SoundManager.shared.startJazz() }
        .onDisappear { SoundManager.shared.stopJazz() }
        .onChange(of: state.isDraw) { isDraw in
            if isDraw {
                SoundManager.shared.playDraw()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { showCat = true }
            }
        }
        .onChange(of: state.winner) { winner in
            if winner != nil {
                SoundManager.shared.playWin()
                showFireworks = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.8) {
                    withAnimation { showFireworks = false }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                        state.nextRound()
                    }
                }
            }
        }
    }
}

#Preview {
    ContentView()
}
