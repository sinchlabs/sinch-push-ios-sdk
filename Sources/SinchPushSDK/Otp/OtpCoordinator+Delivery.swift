import Foundation

/// Delivery: only while the app is active. To the host's delegate (every open request once, with the code, no template
/// fetch, D17) or to the SDK screen (one at a time, the oldest pending first).
extension OtpCoordinator {
    func dispatch() {
        guard isEnabled, deps.isAppActive() else { return }
        if let delegate {
            handOff(to: delegate)
        } else {
            presentNext()
        }
    }

    private func handOff(to delegate: SinchOtpDelegate) {
        // Any callback may log out: the old identity's entries are not handed off after that.
        let epoch = self.epoch
        for entry in entries where entry.state == .pending {
            if entry.request.expiresAt <= deps.now() {
                expire(entry)
                guard epoch == self.epoch else { return }
                continue
            }
            entry.state = .handedOff
            emit(.delegated(requestId: entry.request.messageId))
            guard epoch == self.epoch else { return }
            guard isEnabled, deps.isAppActive(), self.delegate === delegate, entry.state == .handedOff else {
                if entry.state == .handedOff { entry.state = .pending }
                dispatch()
                return
            }
            delegate.otpRequestReceived(entry.request)
            guard epoch == self.epoch else { return }
        }
    }

    private func presentNext() {
        guard presentingId == nil, !deps.presenter.isPresenting,
              let entry = entries.first(where: { $0.state == .pending }) else { return }
        let id = entry.request.messageId
        presentingId = id
        entry.state = .resolving
        let generation = presentGen
        let epoch = self.epoch
        Task { [self] in
            // Automatic server appearance is disabled for v1. The lab still calls the resolver explicitly.
            // let (template, source) = await deps.templates.resolve(
            //     templateId: entry.request.templateId, pushedVersion: entry.request.templateVersion)
            guard generation == presentGen, epoch == self.epoch, presentingId == id, entry.state == .resolving else {
                return
            }
            if entry.request.expiresAt <= deps.now() {
                expire(entry)
                return
            }
            // A host can install a delegate after the received event and before this task runs.
            guard isEnabled, deps.isAppActive(), delegate == nil else {
                dropPresentation(animated: false)
                dispatch()
                return
            }
            let snapshot = appearance ?? OtpAppearance()
            let template = entry.previewTemplate ?? snapshot.resolved(for: entry.request.mode)
            let logo = entry.simulated || entry.isFallback ? nil : OtpAppearance.mediaURL(snapshot.logoUrl)
            var offlineTemplate = template
            if entry.simulated { offlineTemplate.imageUrl = "" }
            entry.state = .shown
            let content = OtpScreenContent(request: entry.request, template: offlineTemplate,
                                           hostLogo: entry.previewLogo, logoURL: logo)
            deps.presenter.present(content) { [weak self] action in
                guard let self, generation == self.presentGen, epoch == self.epoch else { return }
                self.userDidAct(action, id: id)
            }
            guard epoch == self.epoch, generation == presentGen, presentingId == id else { return }
            emit(.shown(requestId: id))
        }
    }

    private func userDidAct(_ action: OtpUserAction, id: String) {
        guard presentingId == id, let entry = entry(id) else { return }
        _ = answer(entry, result: OtpResultPolicy.value(for: action, request: entry.request))
    }

    /// Takes the screen away. An unanswered request goes back to `pending`.
    func dropPresentation(animated: Bool) {
        guard let id = presentingId else { return }
        if let entry = entry(id), entry.state == .resolving || entry.state == .shown { entry.state = .pending }
        presentGen += 1
        presentingId = nil
        if deps.presenter.isPresenting { deps.presenter.dismiss(animated: animated) }
    }
}
