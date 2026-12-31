// Access under ControlHub.lock. An old socket must never lift a newer touch.
struct TouchOwner {
    private var owner: ObjectIdentifier?
    private var usb = false

    mutating func accept(_ session: AnyObject, usb: Bool, action: String) -> Bool {
        switch action {
        case "down":
            owner = ObjectIdentifier(session)
            self.usb = usb
            return true
        case "move":
            return owner == ObjectIdentifier(session)
        case "up", "cancel":
            return release(session) != nil
        default:
            return false
        }
    }

    mutating func release(_ session: AnyObject) -> Bool? {
        guard owner == ObjectIdentifier(session) else { return nil }
        return releaseAll()
    }

    mutating func releaseAll() -> Bool? {
        guard owner != nil else { return nil }
        owner = nil
        return usb
    }
}
