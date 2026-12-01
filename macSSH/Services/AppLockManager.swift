//
//  AppLockManager.swift
//  macSSH
//
//  Manages app lock state and biometric authentication preferences
//

import Foundation
import SwiftUI
import AppKit

enum InactivityTimeout: Int, CaseIterable, Sendable, Identifiable {
    case oneMinute = 60
    case fiveMinutes = 300
    case fifteenMinutes = 900
    case thirtyMinutes = 1800
    case oneHour = 3600

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .oneMinute: return "1 minute"
        case .fiveMinutes: return "5 minutes"
        case .fifteenMinutes: return "15 minutes"
        case .thirtyMinutes: return "30 minutes"
        case .oneHour: return "1 hour"
        }
    }
}

@MainActor
@Observable
final class AppLockManager {
    static let shared = AppLockManager()

    // MARK: - State

    private(set) var isLocked = false
    private(set) var isAuthenticating = false
    private(set) var authenticationError: String?

    // MARK: - Preferences (stored, synced to UserDefaults)

    private(set) var isBiometricLockEnabled: Bool = false {
        didSet {
            guard isInitialized else { return }
            UserDefaults.standard.set(isBiometricLockEnabled, forKey: Keys.biometricLockEnabled)
            if !isBiometricLockEnabled {
                isLocked = false
                authenticationError = nil
                cancelInactivityTimer()
            } else {
                resetInactivityTimer()
            }
            persistSettingsToConfiguration()
        }
    }

    var lockOnAppResume: Bool = false {
        didSet {
            guard isInitialized else { return }
            UserDefaults.standard.set(lockOnAppResume, forKey: Keys.lockOnAppResume)
            persistSettingsToConfiguration()
        }
    }

    var lockBeforeConnection: Bool = false {
        didSet {
            guard isInitialized else { return }
            UserDefaults.standard.set(lockBeforeConnection, forKey: Keys.lockBeforeConnection)
            persistSettingsToConfiguration()
        }
    }

    var lockAfterInactivity: Bool = false {
        didSet {
            guard isInitialized else { return }
            UserDefaults.standard.set(lockAfterInactivity, forKey: Keys.lockAfterInactivity)
            if lockAfterInactivity {
                resetInactivityTimer()
            } else {
                cancelInactivityTimer()
            }
            persistSettingsToConfiguration()
        }
    }

    var inactivityTimeout: InactivityTimeout = .fiveMinutes {
        didSet {
            guard isInitialized else { return }
            UserDefaults.standard.set(inactivityTimeout.rawValue, forKey: Keys.inactivityTimeout)
            resetInactivityTimer()
            persistSettingsToConfiguration()
        }
    }

    // MARK: - Dependencies

    private let biometricService: BiometricAuthServiceProtocol
    @ObservationIgnored private var isInitialized = false
    @ObservationIgnored private var isApplyingImportedSettings = false
    @ObservationIgnored private var backgroundObserver: Any?
    @ObservationIgnored private var activityObserver: Any?
    @ObservationIgnored private var localEventMonitor: Any?
    @ObservationIgnored private var lastActivityRecordTime: CFAbsoluteTime = 0
    @ObservationIgnored private var inactivityTimer: Timer?

    // MARK: - Constants

    private enum Keys {
        static let biometricLockEnabled = "com.macSSH.biometricLockEnabled"
        static let lockOnAppResume = "com.macSSH.lockOnAppResume"
        static let lockBeforeConnection = "com.macSSH.lockBeforeConnection"
        static let lockAfterInactivity = "com.macSSH.lockAfterInactivity"
        static let inactivityTimeout = "com.macSSH.inactivityTimeout"
    }

    // MARK: - Initialization

    private init(biometricService: BiometricAuthServiceProtocol = BiometricAuthService.shared) {
        self.biometricService = biometricService

        // Load persisted preferences without firing didSet side effects during singleton init
        self.isBiometricLockEnabled = UserDefaults.standard.bool(forKey: Keys.biometricLockEnabled)
        self.lockOnAppResume = UserDefaults.standard.bool(forKey: Keys.lockOnAppResume)
        self.lockBeforeConnection = UserDefaults.standard.bool(forKey: Keys.lockBeforeConnection)
        self.lockAfterInactivity = UserDefaults.standard.bool(forKey: Keys.lockAfterInactivity)
        let rawTimeout = UserDefaults.standard.integer(forKey: Keys.inactivityTimeout)
        self.inactivityTimeout = InactivityTimeout(rawValue: rawTimeout) ?? .fiveMinutes

        self.isInitialized = true
        setupObservers()
    }

    // MARK: - Public Methods

    /// Called on app launch to lock if enabled
    func lockIfNeeded() {
        guard isBiometricLockEnabled else { return }
        isLocked = true
        authenticationError = nil
        logInfo("App locked on launch", category: .auth)
    }

    /// Attempt to unlock the app
    func unlock() {
        Task { @MainActor in
            let success = await performAuthentication(reason: "Unlock macSSH")
            if success {
                resetInactivityTimer()
            }
        }
    }

    /// Authenticate before a connection attempt. Returns true if allowed.
    func authenticateForConnection() async -> Bool {
        guard isBiometricLockEnabled, lockBeforeConnection else {
            return true
        }

        logInfo("Authenticating for connection", category: .auth)
        let success = await performAuthentication(reason: "Authenticate to connect")
        if success {
            resetInactivityTimer()
        }
        return success
    }

    /// Enable biometric lock (no auth needed to enable)
    func enableBiometricLock() {
        isBiometricLockEnabled = true
        AnalyticsService.trackBiometricToggled(enabled: true)
        logInfo("Biometric lock enabled", category: .auth)
    }

    /// Disable biometric lock (requires authentication first)
    /// Returns true if the lock was successfully disabled.
    @discardableResult
    func disableBiometricLock() async -> Bool {
        let success = await performAuthentication(reason: "Authenticate to disable Touch ID lock")
        guard success else {
            logInfo("Biometric lock disable denied: auth failed", category: .auth)
            return false
        }
        isBiometricLockEnabled = false
        AnalyticsService.trackBiometricToggled(enabled: false)
        logInfo("Biometric lock disabled after authentication", category: .auth)
        return true
    }

    /// Record user activity to reset the inactivity timer
    func recordActivity() {
        guard isBiometricLockEnabled, lockAfterInactivity, !isLocked else { return }
        resetInactivityTimer()
    }

    /// Applies security settings imported explicitly from an external configuration file
    func applyImportedSettings(_ settings: AppSettingsData) {
        isApplyingImportedSettings = true
        defer { isApplyingImportedSettings = false }

        if let bioEnabled = settings.biometricLockEnabled,
           bioEnabled,
           biometricService.isBiometricAvailable(),
           !isBiometricLockEnabled {
            isBiometricLockEnabled = true
        }
        if let lockOnResume = settings.lockOnAppResume {
            lockOnAppResume = lockOnResume
        }
        if let lockBeforeConn = settings.lockBeforeConnection {
            lockBeforeConnection = lockBeforeConn
        }
        if let lockInactivity = settings.lockAfterInactivity {
            lockAfterInactivity = lockInactivity
        }
        if let timeoutSeconds = settings.inactivityTimeoutSeconds,
           let timeout = InactivityTimeout(rawValue: timeoutSeconds) {
            inactivityTimeout = timeout
        }
        UserDefaults.standard.synchronize()
    }

    // MARK: - Private Methods

    private func persistSettingsToConfiguration() {
        UserDefaults.standard.synchronize()
        guard !isApplyingImportedSettings else { return }
        ConfigurationService.shared.syncSettingsToCurrentFileIfNeeded(appLock: self)
    }

    @discardableResult
    private func performAuthentication(reason: String) async -> Bool {
        guard !isAuthenticating else { return false }

        isAuthenticating = true
        authenticationError = nil

        let result = await biometricService.authenticate(reason: reason)

        isAuthenticating = false

        switch result {
        case .success:
            isLocked = false
            authenticationError = nil
            logInfo("Authentication succeeded", category: .auth)
            AnalyticsService.trackBiometricResult(success: true)
            NotificationCenter.default.post(name: .appDidUnlock, object: nil)
            return true

        case .failure(let error):
            switch error {
            case .userCancelled:
                logInfo("Authentication cancelled by user", category: .auth)
            default:
                authenticationError = error.localizedDescription
                logWarning("Authentication failed: \(error.localizedDescription)", category: .auth)
            }
            AnalyticsService.trackBiometricResult(success: false)
            return false
        }
    }

    private func lock(reason: String) {
        guard isBiometricLockEnabled, !isLocked else { return }
        isLocked = true
        authenticationError = nil
        cancelInactivityTimer()
        logInfo("App locked: \(reason)", category: .auth)
    }

    // MARK: - Inactivity Timer

    private func resetInactivityTimer() {
        cancelInactivityTimer()
        guard isBiometricLockEnabled, lockAfterInactivity, !isLocked else { return }

        let seconds = TimeInterval(inactivityTimeout.rawValue)
        inactivityTimer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.lock(reason: "inactivity timeout")
            }
        }
    }

    private func cancelInactivityTimer() {
        inactivityTimer?.invalidate()
        inactivityTimer = nil
    }

    // MARK: - Observers

    private func setupObservers() {
        // Lock when app goes to background (if enabled; skip while Touch ID sheet is presenting)
        backgroundObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.isBiometricLockEnabled, self.lockOnAppResume, !self.isAuthenticating {
                    self.lock(reason: "app went to background")
                }
            }
        }

        // Reset inactivity timer on app activation
        activityObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.recordActivity()
            }
        }

        // Reset inactivity timer on local mouse/keyboard interaction (throttled to every 5s)
        localEventMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .keyDown, .scrollWheel]
        ) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self else { return }
                let now = CFAbsoluteTimeGetCurrent()
                if now - self.lastActivityRecordTime >= 5.0 {
                    self.lastActivityRecordTime = now
                    self.recordActivity()
                }
            }
            return event
        }
    }
}
