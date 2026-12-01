//
//  EventMonitor.swift
//  FluidMenuBarExtra
//
//  Created by Lukas Romsicki on 2022-12-17.
//  Copyright © 2022 Lukas Romsicki.
//

import AppKit

class EventMonitor {
    fileprivate let mask: NSEvent.EventTypeMask
    fileprivate var monitor: Any?
    fileprivate let remove: (Any) -> Void

    fileprivate init(mask: NSEvent.EventTypeMask, remove: @escaping (Any) -> Void) {
        self.mask = mask
        self.remove = remove
    }

    deinit {
        stop()
    }

    func start() {
        fatalError("start must be implemented by a subclass of EventMonitor")
    }

    func stop() {
        if let monitor {
            remove(monitor)
            self.monitor = nil
        }
    }
}

final class LocalEventMonitor: EventMonitor {
    typealias Handler = (NSEvent) -> NSEvent?

    private let handler: Handler
    private let add: (NSEvent.EventTypeMask, @escaping Handler) -> Any?

    init(mask: NSEvent.EventTypeMask, handler: @escaping Handler,
         add: @escaping (NSEvent.EventTypeMask, @escaping Handler) -> Any? = { NSEvent.addLocalMonitorForEvents(matching: $0, handler: $1) },
         remove: @escaping (Any) -> Void = { NSEvent.removeMonitor($0) }) {
        self.handler = handler
        self.add = add
        super.init(mask: mask, remove: remove)
    }

    override func start() {
        // Starting twice must not drop the first token: it could never be removed again.
        stop()
        monitor = add(mask, handler)
    }
}

final class GlobalEventMonitor: EventMonitor {
    typealias Handler = (NSEvent) -> Void

    private let handler: Handler
    private let add: (NSEvent.EventTypeMask, @escaping Handler) -> Any?

    init(mask: NSEvent.EventTypeMask, handler: @escaping Handler,
         add: @escaping (NSEvent.EventTypeMask, @escaping Handler) -> Any? = { NSEvent.addGlobalMonitorForEvents(matching: $0, handler: $1) },
         remove: @escaping (Any) -> Void = { NSEvent.removeMonitor($0) }) {
        self.handler = handler
        self.add = add
        super.init(mask: mask, remove: remove)
    }

    override func start() {
        stop()
        monitor = add(mask, handler)
    }
}
