import EditorCore
import SwiftUI

/// Connects to an Immich server: name, URL and API key, with a Test button that
/// validates reachability + the key before the final Connect commit.
struct AddImmichServerSheet: View {
    let app: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var urlText = ""
    @State private var apiKey = ""
    @State private var connecting = false
    @State private var errorMessage: String?
    @State private var testing = false
    @State private var testResult: String?
    @State private var testSucceeded = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name", text: $name)
                    TextField("Server URL", text: $urlText)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                        #endif
                    SecureField("API Key", text: $apiKey)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                        #endif
                } footer: {
                    Text("The key stays in this device's keychain. Only the rendered copies you export are sent to the server; its originals and your local edits are never modified.")
                }
                if let errorMessage {
                    Section { Text(errorMessage).themedDestructive() }
                }
                if let testResult {
                    Section {
                        if testSucceeded {
                            Text(testResult)
                        } else {
                            Text(testResult).themedDestructive()
                        }
                    }
                }
            }
            .themedSheetList()
            .navigationTitle("Immich Server")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem {
                    Button(testing ? "Testing…" : "Test") { Task { await test() } }
                        .disabled(urlText.isEmpty || apiKey.isEmpty || testing)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(connecting ? "Connecting…" : "Connect") { Task { await connect() } }
                        .disabled(urlText.isEmpty || apiKey.isEmpty || connecting)
                }
            }
        }
        .themedSheetSurface()
        .frame(minWidth: 420, minHeight: 320)
    }

    private func test() async {
        guard let url = URL(string: urlText), url.host() != nil else {
            testResult = "Enter a full URL, like https://immich.example.com"
            testSucceeded = false
            return
        }
        testing = true
        testResult = nil
        do {
            testResult = try await app.testImmichConnection(url: url, apiKey: apiKey)
            testSucceeded = true
        } catch {
            testResult = error.localizedDescription
            testSucceeded = false
        }
        testing = false
    }

    private func connect() async {
        guard let url = URL(string: urlText), let host = url.host() else {
            errorMessage = "Enter a full URL, like https://immich.example.com"
            return
        }
        connecting = true
        errorMessage = nil
        do {
            try await app.addImmichServer(name: name.isEmpty ? host : name, url: url, apiKey: apiKey)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
        connecting = false
    }
}