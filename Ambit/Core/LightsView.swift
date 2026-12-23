import SwiftUI

/// The way in, under the instruments on the main screen.
struct LightsRow: View {
    @ObservedObject var model: LightsModel
    let open: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Button(action: open) {
                HStack(spacing: 10) {
                    Image(systemName: model.connected && model.enabled ? "lightbulb.fill" : "lightbulb")
                        .foregroundStyle(LightsView.tint)
                        .frame(width: 18)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Room lights").font(.subheadline).foregroundStyle(.white)
                        Text(model.connected ? model.status : "Let your Hue lights play along")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                    if !model.connected {
                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Opens the lights page")
            if model.connected {
                Toggle("", isOn: $model.enabled)
                    .labelsHidden()
                    .tint(LightsView.tint)
                    .accessibilityLabel("Room lights on")
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color.white.opacity(0.04)))
    }
}

/// Connecting a bridge, one step at a time; then the room, a switch and a brightness ceiling.
struct LightsView: View {
    @ObservedObject var model: LightsModel
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var confirmForget = false

    static let tint = Color(red: 1.0, green: 0.8, blue: 0.45)

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    LampStrip(lamps: model.shown)
                    content
                    if let n = model.note {
                        Label(n, systemImage: "exclamationmark.circle")
                            .font(.callout)
                            .foregroundStyle(.orange)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(20)
            }
            .navigationTitle("Room lights")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .preferredColorScheme(.dark)
        .onAppear { model.watch(true) }
        .onDisappear {
            model.watch(false)
            if model.setup != .done { model.cancelSetup() }
        }
    }

    @ViewBuilder private var content: some View {
        switch model.setup {
        case .start:
            step(1, "Find your bridge",
                 "Ambit can play your Philips Hue lights along with the music. You need a Hue Bridge on this Wi-Fi; iOS will ask if Ambit may look for it.")
            main("Look for my bridge", icon: "magnifyingglass") { model.findBridge() }
            DisclosureGroup("Type in its address instead") {
                HStack {
                    TextField("192.168.1.20", text: $address)
                        .keyboardType(.numbersAndPunctuation)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { model.connect(address: address) }
                    Button("Connect") { model.connect(address: address) }
                        .disabled(address.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                .padding(.top, 8)
                Text("In the Hue app, it's under Settings › Bridges.")
                    .font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .font(.callout)
            .tint(LightsView.tint)
            Text("The lamps above are a preview. Press Play on the main screen, and they move as yours will.")
                .font(.caption).foregroundStyle(.secondary)

        case .searching:
            step(1, "Looking for your bridge", "This takes a few seconds.")
            ProgressView().frame(maxWidth: .infinity)
            cancel

        case .choose(let hits):
            step(1, "Which bridge?", "More than one answered. The ID is printed on the back of each.")
            ForEach(hits) { h in
                pickRow("Bridge \(h.id.suffix(6).uppercased())", detail: h.host) { model.choose(h) }
            }
            cancel

        case .pressButton:
            step(2, "Press the button on the bridge",
                 "It's the round one on top. That's how the bridge knows you're at home and mean it. Ambit is waiting and will carry on by itself.")
            Image(systemName: "button.programmable")
                .font(.system(size: 64, weight: .ultraLight))
                .foregroundStyle(LightsView.tint)
                .symbolEffect(.pulse)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
            cancel

        case .pickRoom:
            step(3, "Choose a room", "Ambit plays only the lamps in the room you pick.")
            if model.areas.isEmpty {
                if model.note == nil {
                    ProgressView().frame(maxWidth: .infinity)
                } else {
                    main("Try again", icon: "arrow.clockwise") { model.loadRooms() }
                }
            }
            ForEach(model.areas) { a in
                pickRow(a.name, detail: "\(a.lampIDs.count) \(a.lampIDs.count == 1 ? "lamp" : "lamps")\(a.isZone ? " · zone" : "")") {
                    model.pick(a)
                }
            }
            if model.connected { cancel }

        case .done:
            ready
        }
    }

    private var ready: some View {
        VStack(alignment: .leading, spacing: 18) {
            Toggle(isOn: $model.enabled) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Lights play along").font(.headline)
                    Text(model.status).font(.caption).foregroundStyle(.secondary)
                }
            }
            .tint(LightsView.tint)
            if model.leftOver {
                main("Put the lights back as they were", icon: "arrow.uturn.backward") { model.putLeftOversBack() }
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("Brightest").font(.subheadline)
                HStack {
                    Image(systemName: "sun.min").foregroundStyle(.secondary)
                    Slider(value: $model.ceiling, in: 10...100, step: 5)
                        .tint(LightsView.tint)
                        .accessibilityLabel("Brightest the lamps may go")
                    Text("\(Int(model.ceiling))%").font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary).frame(width: 40, alignment: .trailing)
                }
            }
            VStack(alignment: .leading, spacing: 8) {
                Text("What you're seeing").font(.headline)
                voice(.bell, "The wash: amber when it's warm out, blue when it's cold, breathing with the wind.")
                voice(.orbit, "Each lamp is a slice of the compass and takes the color of the satellites there. One passing straight overhead is a slow gold swell.")
                voice(.aether, "A pale blue drift, quicker in a restless radio room.")
                voice(.motif, "A rose glow while the piano speaks.")
                Text("The pad mixes the lights as it mixes the sound. Everything is a slow fade, never a flash. A lamp you switch off stays off, and when the music stops the lights go back to how they were.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 14) {
                Button("Change room") { model.loadRooms() }
                Button("Forget this bridge", role: .destructive) { confirmForget = true }
            }
            .font(.callout)
            .confirmationDialog("Forget this bridge?", isPresented: $confirmForget, titleVisibility: .visible) {
                Button("Forget", role: .destructive) { model.forget() }
            } message: {
                Text("Ambit deletes its key. To connect again, you'll press the bridge's button again.")
            }
        }
    }

    // MARK: Pieces

    private func step(_ n: Int, _ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("STEP \(n) OF 3").font(.caption2.weight(.semibold)).tracking(1).foregroundStyle(LightsView.tint)
            Text(title).font(.title2.weight(.semibold))
            Text(text).font(.callout).foregroundStyle(.secondary)
        }
    }

    private func main(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon).font(.headline).foregroundStyle(.black)
                .frame(maxWidth: .infinity).padding(.vertical, 10)
        }
        .buttonStyle(.borderedProminent)
        .tint(LightsView.tint)
    }

    private var cancel: some View {
        Button("Cancel") { model.cancelSetup() }.font(.callout).frame(maxWidth: .infinity)
    }

    private func pickRow(_ title: String, detail: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.body).foregroundStyle(.white)
                    Text(detail).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
            }
            .padding(14)
            .background(RoundedRectangle(cornerRadius: 12).fill(Color.white.opacity(0.06)))
        }
        .buttonStyle(.plain)
    }

    private func voice(_ l: Layer, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Circle().fill(l.color).frame(width: 7, height: 7)
            Text("\(Text(l.name).bold()): \(text)").font(.callout)
        }
    }
}

/// The lamps as the score has them now.
private struct LampStrip: View {
    let lamps: [LampState]

    var body: some View {
        HStack(spacing: lamps.count > 8 ? 4 : 10) {
            ForEach(Array(lamps.enumerated()), id: \.offset) { _, s in
                let c = Color(.sRGBLinear, red: s.color.r, green: s.color.g, blue: s.color.b)
                Circle()
                    .fill(c.opacity(0.12 + 0.88 * s.level))
                    .shadow(color: c.opacity(s.level), radius: 14)
                    .frame(maxWidth: 54)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 64, maxHeight: 64)
        .padding(.vertical, 12)
        .background(RoundedRectangle(cornerRadius: 16).fill(Color.black))
        .animation(.easeInOut(duration: 0.6), value: lamps)
        .accessibilityHidden(true)
    }
}
