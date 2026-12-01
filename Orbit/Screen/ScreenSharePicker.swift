import AppKit
@preconcurrency import ScreenCaptureKit

@MainActor final class ScreenSharePicker: NSObject, SCContentSharingPickerObserver {
    private var completion: ((Result<SCContentFilter, Error>) -> Void)?
    private var isObserving = false

    func choose(window: Bool, completion: @escaping (Result<SCContentFilter, Error>) -> Void) {
        close()
        self.completion = completion
        let picker = SCContentSharingPicker.shared
        var config = SCContentSharingPickerConfiguration()
        config.allowedPickerModes = window ? [.singleWindow] : [.singleDisplay]
        config.allowsChangingSelectedContent = false
        picker.defaultConfiguration = config
        picker.maximumStreamCount = 1
        picker.add(self)
        isObserving = true
        picker.isActive = true
        picker.present(using: window ? .window : .display)
    }

    func close() {
        completion = nil
        guard isObserving else { return }
        let picker = SCContentSharingPicker.shared
        picker.remove(self)
        picker.isActive = false
        isObserving = false
    }

    private func finish(_ result: Result<SCContentFilter, Error>) {
        guard let completion else { return }
        self.completion = nil
        if case .failure = result { close() }
        completion(result)
    }

    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didUpdateWith filter: SCContentFilter, for stream: SCStream?) {
        guard stream == nil else { return }
        Task { @MainActor in finish(.success(filter)) }
    }

    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) {
        guard stream == nil else { return }
        Task { @MainActor in finish(.failure(CancellationError())) }
    }

    nonisolated func contentSharingPickerStartDidFailWithError(_ error: any Error) {
        Task { @MainActor in finish(.failure(error)) }
    }
}
