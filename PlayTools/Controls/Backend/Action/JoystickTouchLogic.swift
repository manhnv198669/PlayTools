//
//  JoystickTouchLogic.swift
//  PlayTools
//
//  Pure decision logic for analog joystick fake touches.
//  Kept free of UIKit and Toucher so it can be unit tested on its own.
//

import CoreGraphics

enum JoystickTouchTransition: Equatable {
    case none, begin, move, end
}

enum JoystickTouchLogic {
    /// Minimum stick travel (Euclidean length of the normalized -1...1 vector)
    /// before a fake touch starts. Small on purpose: one step of an 8-bit axis is ~0.0078,
    /// so this only filters resting noise instead of eating half the stick travel.
    static let stickDeadzone: CGFloat = 0.02

    /// Minimum on-screen distance (points, |dx| + |dy|) used by mouse-driven joysticks.
    static let mouseDeadzone: CGFloat = 16

    static func isStickActive(deltaX: CGFloat, deltaY: CGFloat,
                              deadzone: CGFloat = stickDeadzone) -> Bool {
        return hypot(deltaX, deltaY) > deadzone
    }

    static func isMouseActive(center: CGPoint, point: CGPoint,
                              deadzone: CGFloat = mouseDeadzone) -> Bool {
        let distance = (center.x - point.x).magnitude + (center.y - point.y).magnitude
        return distance >= deadzone
    }

    static func transition(active: Bool, begun: Bool) -> JoystickTouchTransition {
        switch (active, begun) {
        case (true, false): return .begin
        case (true, true): return .move
        case (false, true): return .end
        case (false, false): return .none
        }
    }
}
