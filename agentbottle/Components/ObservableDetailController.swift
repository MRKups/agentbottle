import AppKit
import Foundation

@MainActor
protocol ObservableDetailController: AnyObject {
    func stopObserving()
}

@MainActor
class ObservingViewController: NSViewController, ObservableDetailController {
    private let observation = ObservationController()
    private var isObserving = false

    override func viewDidLoad() {
        super.viewDidLoad()
        startObservingIfNeeded()
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        startObservingIfNeeded()
    }

    override func viewDidDisappear() {
        super.viewDidDisappear()
        stopObserving()
    }

    func renderObservedState() {}

    func startObservingIfNeeded() {
        guard !isObserving else { return }
        isObserving = true
        observation.observe { [weak self] in
            self?.renderObservedState()
        }
    }

    func stopObserving() {
        observation.stop()
        isObserving = false
    }
}
