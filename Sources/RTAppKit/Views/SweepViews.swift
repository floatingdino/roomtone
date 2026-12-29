import RTMeasure
import SwiftUI

// What every sweeping step of the wizard shows: the curve while it is captured, the confidence reached, the question a
// stopped run has, and the level and volume limit, adjustable right there.

/// "Confidence 92%", green from the target on.
struct ConfidenceBadge: View {
    let confidence: SweepConfidence
    var compact = false

    var body: some View {
        HStack(spacing: 6) {
            Text(compact ? "\(confidence.percent)%" : "Confidence \(confidence.percent)%").font(.callout.weight(.semibold).monospacedDigit())
            if !compact {
                ProgressView(value: confidence.value).progressViewStyle(.linear).tint(color).frame(width: 90)
            }
        }
        .foregroundStyle(color)
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Confidence").accessibilityValue("\(confidence.percent) percent")
        .help(help)
    }

    private var color: Color { confidence.isReached ? .green : .orange }
    private var help: String {
        "How far the curve stands above the noise and how well repeated sweeps agree. Sweeping stops at \(Int(SweepConfidence.target * 100))%."
            + (confidence.isReached ? "" : confidence.weakRange.map { " Held back by \(Fmt.range($0))." } ?? "")
    }
}

/// The running sweep: its curve as it comes in, over the average so far.
struct LiveSweepView: View {
    let wizard: MeasurementWizardModel

    var body: some View {
        if let live = wizard.liveSweep {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(live.label + (live.number > 1 ? ": sweep \(live.number)" : "")).font(.subheadline.weight(.semibold))
                    Text("\(Fmt.range(live.range)) at \(Fmt.dbfs(live.levelDBFS))").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    if let c = live.confidence { ConfidenceBadge(confidence: c) }
                    if wizard.adaptiveSweeps && (wizard.step == .measure || wizard.currentSweepRole == .subwoofer) {
                        Button(wizard.sweepStopRequested ? "Finishing…" : "Finish after this sweep") { wizard.stopSweeps() }
                            .controlSize(.small).disabled(wizard.sweepStopRequested)
                            .help("Play no further sweeps; you can then keep the result or carry on.")
                    }
                }
                if let plot = wizard.liveSweepPlot { ResponsePlotView(model: plot).frame(minHeight: 220) }
                if live.isClipping {
                    Label("The microphone input is clipping" + (wizard.adaptiveSweeps ? "; this sweep will be repeated more quietly." : "."), systemImage: "xmark.octagon")
                        .font(.callout).foregroundStyle(.red)
                }
            }
        }
    }
}

/// The question a stopped run has, with its answers.
struct SweepRequestPanel: View {
    let wizard: MeasurementWizardModel

    var body: some View {
        if let r = wizard.sweepRequest, !wizard.busy {
            GroupBox {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Label(r.title, systemImage: "questionmark.circle").font(.headline)
                        Spacer()
                        if let c = r.confidence, r.canKeep { ConfidenceBadge(confidence: c) }
                    }
                    Text(r.message).font(.callout).fixedSize(horizontal: false, vertical: true)
                    HStack {
                        if r.needsVolume {
                            Button("Allow 6 dB louder and continue") { Task { await wizard.continueSweeps(raisingLimit: true) } }
                                .buttonStyle(.borderedProminent).disabled(!wizard.canRaiseCeiling)
                        } else {
                            Button(r.startsOver ? "Try again" : r.request == .stopped ? "Continue" : "Sweep more") { Task { await wizard.continueSweeps() } }
                                .buttonStyle(.borderedProminent)
                        }
                        if r.canKeep {
                            Button(r.hasMorePasses ? "Keep this and go on" : "Keep this") { Task { await wizard.acceptSweeps() } }
                        }
                    }
                }
                .padding(4).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

/// Sweep level and volume limit, without going back to the level check. The limit can also go up while a sweep plays:
/// it applies from the next one.
struct SweepVolumePanel: View {
    let wizard: MeasurementWizardModel
    let role: SweepRole

    var body: some View {
        let level = Fmt.dbfs(wizard.sweepLevel(role))
        HStack(spacing: 8) {
            Text("Sweep level")
            Button { wizard.lowerSweepLevel(role) } label: { Image(systemName: "minus") }
                .disabled(wizard.busy).accessibilityLabel("Lower sweep level").accessibilityValue(level)
            Text(level).monospacedDigit()
            Button { wizard.raiseSweepLevel(role) } label: { Image(systemName: "plus") }
                .disabled(!wizard.canRaiseSweepLevel(role)).accessibilityLabel("Raise sweep level").accessibilityValue(level)
                .help("Up to 6 dB above the loudest level the microphone has heard, within the volume limit.")
            Divider().frame(height: 14)
            Text("Volume limit")
            Text(Fmt.dbfs(wizard.ceilingDBFS)).monospacedDigit()
            Button("Allow 6 dB louder") { wizard.raiseCeiling() }.disabled(!wizard.canRaiseCeiling)
                .help("Sweeps never go above this limit (at most \(Fmt.dbfs(AudioSafety.hardMaxDBFS))).")
            Spacer(minLength: 0)
        }
        .font(.callout).controlSize(.small)
    }
}

/// Everything above, as the sweeping steps show it.
struct SweepPanels: View {
    let wizard: MeasurementWizardModel
    let role: SweepRole

    var body: some View {
        LiveSweepView(wizard: wizard)
        SweepRequestPanel(wizard: wizard)
        SweepVolumePanel(wizard: wizard, role: role)
    }
}
