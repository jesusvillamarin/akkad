import AkkadCore
import AkkadTranslation
import SwiftUI
import Translation

/// "They speak · I speak · Listen to · Engine → Start", in the menu bar window.
struct SetupView: View {
  @Bindable var model: AppModel
  /// Set to ask macOS for the language download; see `prepareLanguagePacks`.
  @State private var packRequest: TranslationSession.Configuration?
  /// The directions already asked for since the last Start click, so a declined download
  /// isn't asked for again.
  @State private var askedPacks: [Direction] = []
  /// True from the click until `beginStart` hands over to the model or the pack prompt.
  @State private var isChecking = false

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("New session")
        .font(.headline)

      Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
        GridRow {
          Text("They speak").foregroundStyle(.secondary)
          languagePicker(selection: theirs)
        }
        GridRow {
          Text("I speak").foregroundStyle(.secondary)
          languagePicker(selection: mine)
        }
        GridRow {
          Text("Listen to").foregroundStyle(.secondary)
          Picker("Listen to", selection: $model.settings.targetApp) {
            ForEach(TargetApp.allCases, id: \.self) { app in
              Text(app.isVerified ? app.displayName : "\(app.displayName) (untested)")
                .tag(app)
            }
          }
          .labelsHidden()
        }
        GridRow {
          Text("Engine").foregroundStyle(.secondary)
          Picker("Engine", selection: $model.settings.engine) {
            ForEach(Engine.allEngines, id: \.self) { engine in
              Text(engine.displayName).tag(engine)
            }
          }
          .labelsHidden()
          .pickerStyle(.segmented)
        }
      }
      .disabled(isBusy)

      if let message = model.setupMessage {
        Text(message)
          .font(.callout)
          .foregroundStyle(.red)
          .fixedSize(horizontal: false, vertical: true)
      }

      HStack {
        if isBusy {
          ProgressView().controlSize(.small)
        }
        Spacer()
        Button("Start") { Task { await beginStart() } }
          .keyboardShortcut(.defaultAction)
          .disabled(isBusy)
      }
    }
    .prepareLanguagePacks(packRequest) { cancelled in
      // Menu closed during the prompt: the user walked away, so don't start behind their back.
      guard !cancelled else {
        packRequest = nil
        return
      }
      // The other direction may still be missing (one download can also cover it).
      let next = await nextLanguagePack()
      guard !Task.isCancelled else {
        packRequest = nil
        return
      }
      packRequest = next
      guard next == nil else { return }
      // Its own task: SwiftUI cancels the translation task when this view goes away (the
      // menu swaps to the running summary), and the session must outlive it.
      Task { await model.start() }
    }
  }

  private var isBusy: Bool { model.isBusy || isChecking || packRequest != nil }

  /// Checks the cheap things first, asks macOS to download the language packs that are
  /// missing, one direction at a time (the downloads continue in `prepareLanguagePacks`), then
  /// starts.
  private func beginStart() async {
    guard !isBusy else { return }
    isChecking = true
    defer { isChecking = false }
    guard model.preflight() else { return }
    askedPacks = []
    if let next = await nextLanguagePack() {
      packRequest = next
      return
    }
    await model.start()
  }

  /// The next direction to ask macOS to download: theirs→mine (the transcript) first, then
  /// mine→theirs (the say-it card). Each is asked for at most once per Start click, and after a
  /// declined download nothing more is asked; `AppModel.start` then uses Claude, and the menu
  /// and the island say so.
  private func nextLanguagePack() async -> TranslationSession.Configuration? {
    let pair = model.settings.languagePair
    let missing = await model.languagePacksToDownload()
    // The last direction asked for is still missing: the download was declined or failed, so
    // the other one isn't asked for either.
    if let last = askedPacks.last, missing.contains(last) { return nil }
    guard let direction = missing.first(where: { !askedPacks.contains($0) }) else { return nil }
    askedPacks.append(direction)
    return TranslationSession.Configuration(
      source: direction.source(in: pair), target: direction.target(in: pair))
  }

  private func languagePicker(selection: Binding<SupportedLanguage>) -> some View {
    Picker("Language", selection: selection) {
      ForEach(SupportedLanguage.allCases) { language in
        Text(language.name).tag(language)
      }
    }
    .labelsHidden()
  }

  private var theirs: Binding<SupportedLanguage> {
    Binding(
      get: { SupportedLanguage(model.settings.languagePair.theirs) ?? .en },
      set: { model.settings.languagePair.theirs = $0.language })
  }

  private var mine: Binding<SupportedLanguage> {
    Binding(
      get: { SupportedLanguage(model.settings.languagePair.mine) ?? .es },
      set: { model.settings.languagePair.mine = $0.language })
  }
}

extension View {
  /// Runs Apple's language-pack consent and download each time `request` becomes non-nil or
  /// changes, then calls `then` whether the user accepted or declined, passing true when the
  /// task was cancelled (the view went away). `then` sets the next request or resets it;
  /// `AppModel.start` re-checks what is installed and falls back to Claude, or explains. Kept as one modifier
  /// so it can move to a longer-lived window if the menu bar window proves too short-lived
  /// for the system's download prompt.
  func prepareLanguagePacks(
    _ request: TranslationSession.Configuration?,
    then: @escaping @MainActor (_ cancelled: Bool) async -> Void
  ) -> some View {
    // Nonisolated (`@Sendable`): `TranslationSession` isn't `Sendable`, so it must stay in
    // this closure's own region rather than the main actor's.
    translationTask(request) { @Sendable session in
      do {
        try await session.prepareTranslation()
      } catch {
        // Declined or failed; `then` decides what happens without the pack.
      }
      await then(Task.isCancelled)
    }
  }
}
