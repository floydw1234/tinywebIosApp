import SwiftUI

/// "Family address": where phones find the family's box, and the founder's
/// way to change it. A box too old to say where it is can't move either.
struct BoxAddressCard: View {
    @ObservedObject var model: AppModel
    @ObservedObject var box: BoxAddressModel
    @State private var typed = ""

    init(model: AppModel) {
        self.model = model
        self.box = model.boxAddress
    }

    private var address: String {
        model.activeFamily.map { BoxBase.box($0.nodeURLString) } ?? ""
    }

    var body: some View {
        Group {
            if box.places != nil { card }
        }
        .task(id: address) {
            typed = address
            await box.load()
        }
    }

    private var card: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 10) {
                Text("Family address").font(.title3).bold()
                Text(box.isOnHomeNetwork
                    ? "\(address) isn't reaching your family's box right now. On your home Wi-Fi TinyWeb still works."
                    : "Phones find your family's box at \(address). If that address stops, TinyWeb still works on your home Wi-Fi.")
                    .font(.subheadline).foregroundStyle(.secondary)
                if model.mayChangeBoxAddress {
                    TextField("Address", text: $typed)
                        .textFieldStyle(.roundedBorder)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button("Change address") { Task { await box.change(to: typed) } }
                        .buttonStyle(.borderedProminent)
                        .disabled(box.isBusy || typed.isEmpty || typed == address)
                    Text("Set the new address up first, so it already reaches the box. Nobody has to join again.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let message = box.message { Text(message).font(.subheadline) }
            }
        }
    }
}
