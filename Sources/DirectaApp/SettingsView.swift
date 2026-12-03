import AppKit
import DirectaKit
import SwiftUI

/** Whether the app checks for a newer release in the background. Read by the
    update poll and toggled in Settings; defaults on. */
enum UpdatePreference {
    static let key = "check for updates"

    static var enabled: Bool {
        UserDefaults.standard.object(forKey: key) as? Bool ?? true
    }

    static func set(_ value: Bool) {
        UserDefaults.standard.set(value, forKey: key)
    }
}

/** The Settings window, opened from the gear at the bottom of the popover. Holds
    the path back to agent hooks after first run, the login item, the update
    preference, and uninstall. Hook state and actions go through the CLI: the app
    links DirectaKit but not the CLI target, and directa never edits a harness's
    settings without a deliberate click here. */
struct SettingsView: View {
    @State private var offers: [HarnessOffer] = []
    @State private var busyHarness: String?
    @State private var hookError: String?
    @State private var launchAtLogin = false
    /** What starts the app at login as last read; nil until the first read
        lands and while a change is in flight, which keeps the toggle
        disabled. */
    @State private var launchAtLoginActual: Bool?
    @State private var launchAtLoginError: String?
    @State private var checkForUpdates = UpdatePreference.enabled
    @State private var confirmingUninstall = false
    @State private var budgetStatus: BudgetStatusResult?
    @State private var budgetPercent = Double(BudgetPolicy.defaultUsablePercent)
    @State private var budgetActualPercent: Int?
    @State private var budgetEditing = false
    @State private var budgetSaving = false
    @State private var budgetSyncing = false
    @State private var budgetError: String?

    private var owner: CLIOwner { SetupPlanner.cliOwner() }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                hooksSection
                Divider()
                budgetSection
                Divider()
                generalSection
                Divider()
                uninstallSection
            }
            .padding(20)
        }
        .frame(width: 460)
        .onAppear {
            AppFocus.promote()
            refreshOffers()
            refreshBudget()
        }
        .task {
            let actual = await BlockingLane.system.run { AppAgentService.startsAtLogin }
            showLaunchAtLogin(actual)
        }
    }

    // MARK: Hooks

    private var hooksSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle("Agent hooks")
            Text(
                "directa feeds each session the project's server status. Turn a harness's hook on or off; directa only edits these files when you click."
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

            if offers.isEmpty {
                Text("No supported agent harnesses detected on this Mac.")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            } else {
                ForEach(offers, id: \.harness) { offer in
                    HStack(spacing: 10) {
                        Text(offer.displayName)
                            .font(.callout)
                        Spacer(minLength: 8)
                        if busyHarness == offer.harness {
                            ProgressView().controlSize(.small)
                        } else if offer.alreadyInstalled {
                            Button("Remove") { toggleHook(offer, install: false) }
                                .controlSize(.small)
                        } else {
                            Button("Install") { toggleHook(offer, install: true) }
                                .controlSize(.small)
                        }
                    }
                }
            }
            if let hookError {
                Text(hookError)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: Machine budget

    private var budgetSection: some View {
        let displayedPercent = Int(budgetPercent.rounded())
        let physicalBytes = ProcessInfo.processInfo.physicalMemory
        let physicalMb = budgetStatus?.physicalMemoryMb ?? BudgetPolicy.physicalMemoryMb(physicalMemoryBytes: physicalBytes)
        let previewBaseMb = Int((Double(physicalMb) * Double(displayedPercent) / 100.0).rounded(.down))
        let previewCores = BudgetPolicy.usableCores(
            cpuCount: ProcessInfo.processInfo.activeProcessorCount, usablePercent: displayedPercent)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                sectionTitle("Machine budget")
                Spacer(minLength: 8)
                Text("\(displayedPercent)% · \(BudgetPolicy.formatGb(mb: previewBaseMb)) GB of \(BudgetPolicy.formatGb(mb: physicalMb)) GB")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                if displayedPercent != BudgetPolicy.defaultUsablePercent {
                    Button("Reset") {
                        commitBudgetPercent(nil)
                    }
                    .controlSize(.small)
                    .disabled(budgetActualPercent == nil || budgetSaving)
                }
            }
            Text(
                "Share of this Mac's RAM and CPU cores available to heavy agent runs (`directa budget run`), minus memory held by running dev servers."
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

            Slider(
                value: $budgetPercent,
                in: Double(BudgetPolicy.minUsablePercent)...Double(BudgetPolicy.maxUsablePercent),
                step: Double(BudgetPolicy.sliderStepPercent)
            ) {
                Text("Machine run budget")
            } onEditingChanged: { editing in
                budgetEditing = editing
                if !editing {
                    let chosen = Int(budgetPercent.rounded())
                    if let actual = budgetActualPercent, chosen != actual {
                        commitBudgetPercent(chosen)
                    }
                }
            }
            .labelsHidden()
            .accessibilityLabel("Machine run budget")
            .accessibilityValue("\(displayedPercent) percent")
            .disabled(budgetActualPercent == nil || budgetSaving)
            .onChange(of: budgetPercent) { _, next in
                guard !budgetSyncing, !budgetEditing, let actual = budgetActualPercent else { return }
                let chosen = Int(next.rounded())
                if chosen != actual {
                    commitBudgetPercent(chosen)
                }
            }

            if let status = budgetStatus {
                let detail: String = {
                    if let overrideMb = status.budgetOverrideMb {
                        return "Pinned to \(BudgetPolicy.formatGb(mb: overrideMb)) GB by DIRECTA_BUDGET_MB · \(status.leases.count) active, \(status.queue.count) waiting"
                    }
                    let availableMb = max(1, previewBaseMb - status.devServerRssMb)
                    return "\(BudgetPolicy.formatGb(mb: availableMb)) GB available (\(status.devServerRssMb) MB dev servers) · \(previewCores) cores · \(status.leases.count) active, \(status.queue.count) waiting"
                }()
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if budgetError == nil {
                Text("Loading machine budget from daemon…")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }

            if let budgetError {
                Text(budgetError)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: General

    private var generalSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionTitle("General")
            /** `onChange` acts only on a value that differs from the last
                read, and the resync after a failed On sets the toggle to that
                read, so the resync never reaches the Off path and never
                records Off for someone who asked for On. */
            Toggle("Start at login", isOn: $launchAtLogin)
                .toggleStyle(.checkbox)
                .disabled(launchAtLoginActual == nil)
                .onChange(of: launchAtLogin) { _, wanted in
                    guard let actual = launchAtLoginActual, wanted != actual else { return }
                    launchAtLoginActual = nil
                    Task {
                        let outcome = await BlockingLane.system.run { AppAgentService.applyUserChoice(wanted) }
                        launchAtLoginError = outcome.error
                        showLaunchAtLogin(outcome.startsAtLogin)
                    }
                }
            if let launchAtLoginError {
                Text(launchAtLoginError)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Toggle("Check for updates in the background", isOn: $checkForUpdates)
                .toggleStyle(.checkbox)
                .onChange(of: checkForUpdates) { _, wanted in
                    UpdatePreference.set(wanted)
                }
        }
    }

    // MARK: Uninstall

    private var uninstallSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle("Uninstall")
            if owner.isHomebrew {
                Text(
                    "This copy is managed by Homebrew. Remove it, its hooks, and its data with:"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                Text(DirectaDistribution.brewUninstallCommand)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                Button("Uninstall in Terminal…") {
                    TerminalRunner.run(
                        title: "directa uninstall", command: DirectaDistribution.brewUninstallCommand)
                }
                .controlSize(.small)
            } else {
                Text(
                    "Removes the background agent, Start at Login, agent hooks, and the CLI, then moves this app to the Trash. Running servers keep going; your data is kept."
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                Button("Uninstall directa…", role: .destructive) {
                    confirmingUninstall = true
                }
                .controlSize(.small)
                .confirmationDialog(
                    "Uninstall directa?", isPresented: $confirmingUninstall, titleVisibility: .visible
                ) {
                    Button("Uninstall", role: .destructive) { performLocalUninstall() }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text(
                        "This removes the agent, Start at Login, hooks, and CLI and moves directa.app to the Trash. Your data is kept unless you remove it by hand."
                    )
                }
            }
        }
    }

    // MARK: Actions

    private func sectionTitle(_ text: String) -> some View {
        Text(text)
            .font(.headline)
    }

    /** The read lands before the toggle moves, so the `onChange` this
        assignment fires finds nothing to apply. */
    private func showLaunchAtLogin(_ actual: Bool) {
        launchAtLoginActual = actual
        launchAtLogin = actual
    }

    private func showBudgetStatus(_ status: BudgetStatusResult) {
        budgetSyncing = true
        budgetStatus = status
        budgetActualPercent = status.usablePercent
        budgetPercent = Double(BudgetPolicy.clampedUsablePercent(status.usablePercent))
        budgetSyncing = false
    }

    private func restoreBudgetPercent() {
        guard let actual = budgetActualPercent else { return }
        budgetSyncing = true
        budgetPercent = Double(BudgetPolicy.clampedUsablePercent(actual))
        budgetSyncing = false
    }

    private func refreshBudget() {
        Task { @MainActor in
            let client = AppDaemon.makeClient()
            do {
                let status = try await client.request(
                    .budgetStatus, params: WireEmpty(), expecting: BudgetStatusResult.self,
                    responseTimeoutSeconds: 5)
                budgetError = nil
                showBudgetStatus(status)
            } catch let error as WireError where error.isUnknownMethod(.budgetStatus) {
                budgetError = "Restart the daemon to configure the machine run budget."
            } catch {
                budgetError = "Start the daemon to configure the machine run budget."
            }
            await client.close()
        }
    }

    private func commitBudgetPercent(_ requested: Int?) {
        guard !budgetSaving else { return }
        budgetSaving = true
        budgetError = nil
        Task { @MainActor in
            let client = AppDaemon.makeClient()
            do {
                let status = try await client.request(
                    .budgetConfigure,
                    params: BudgetConfigureParams(usablePercent: requested),
                    expecting: BudgetStatusResult.self,
                    responseTimeoutSeconds: 5)
                showBudgetStatus(status)
            } catch let error as WireError where error.isUnknownMethod(.budgetConfigure) {
                budgetError = "Restart the daemon to save machine budget changes."
                restoreBudgetPercent()
            } catch {
                budgetError = error.localizedDescription
                restoreBudgetPercent()
            }
            await client.close()
            budgetSaving = false
        }
    }

    private func refreshOffers() {
        Task { @MainActor in
            offers = await Task.detached(priority: .userInitiated) {
                SetupPlanner.harnessOffers()
            }.value
        }
    }

    /** Runs the bundled CLI for the hook action, recording the owner's CLI path
        so a brew install points hooks at the stable shim rather than the internal
        bundle path the CLI would otherwise resolve to. */
    private func toggleHook(_ offer: HarnessOffer, install: Bool) {
        guard let cli = SetupPerformer.resourceURLs()?.cli else {
            hookError = "This copy of directa.app is missing its bundled CLI."
            return
        }
        busyHarness = offer.harness
        hookError = nil
        let recordPath = owner.cliPath.path
        let harness = offer.harness
        Task { @MainActor in
            let result = await Task.detached(priority: .userInitiated) {
                install
                    ? LaunchdAdmin.shell(
                        cli.path,
                        ["hook", "install", "--harness", harness, "--cli-path", recordPath])
                    : LaunchdAdmin.shell(cli.path, ["hook", "uninstall", "--harness", harness])
            }.value
            if result.status != 0 {
                hookError = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            busyHarness = nil
            refreshOffers()
        }
    }

    /** Non-Homebrew uninstall: drop launch items in-process (this is already
        the hosting app), then shell the CLI for hooks and binaries, then move
        this bundle to the Trash, and only then unregister the app's own
        agent, which ends this process when launchd started it. A running
        bundle can be trashed because the process holds the inode. */
    private func performLocalUninstall() {
        guard let cli = SetupPerformer.resourceURLs()?.cli else {
            hookError = "This copy of directa.app is missing its bundled CLI."
            return
        }
        AppAgentService.uninstallInProgress = true
        Task { @MainActor in
            _ = await Task.detached(priority: .userInitiated) {
                try? await AgentService.unregisterLaunchItemsButAppAgent()
                await LaunchdAdmin.shell(cli.path, ["uninstall"])
            }.value
            try? FileManager.default.trashItem(
                at: Bundle.main.bundleURL, resultingItemURL: nil)
            await BlockingLane.system.run { AppAgentService.unregister() }
            NSApp.terminate(nil)
        }
    }
}
