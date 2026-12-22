import AppKit
import GameController

// AppKit hardware keys -> WinPR virtual keys -> Sunshine. Keep the extended
// bit separate from the low byte so numpad Enter and Return remain distinct.
final class GameInput {
    enum Event: Equatable {
        case key(Int16,Bool,Int8)
        case button(Int32,Bool)
        case relative(Int16,Int16)
        case absolute(Int16,Int16,Int16,Int16)
        case wheel(Int16)
    }

    static func send(_ event:Event) {
        switch event {
        case let .key(code,down,flags):
            LiSendKeyboardEvent(code,Int8(down ? KEY_ACTION_DOWN : KEY_ACTION_UP),flags)
        case let .button(code,down):
            LiSendMouseButtonEvent(Int8(down ? BUTTON_ACTION_PRESS : BUTTON_ACTION_RELEASE),code)
        case let .relative(x,y): LiSendMouseMoveEvent(x,y)
        case let .absolute(x,y,w,h): LiSendMousePositionEvent(x,y,w,h)
        case let .wheel(y): LiSendHighResScrollEvent(y)
        }
    }

    private let post: (Event) -> Void
    private var keys = Set<Int32>()
    private var buttons = Set<Int32>()
    private var dx = 0.0, dy = 0.0, wheel = 0.0
    init(post:@escaping (Event) -> Void = GameInput.send) { self.post = post }

    func key(_ code:UInt16, _ down:Bool) {
        let vk = desk_virtual_key(Int32(code))
        guard vk & 0xff != 0xff, vk > 0, vk & 0xff != 0x5b, vk & 0xff != 0x5c else { return }
        change(vk,down)
    }

    private func change(_ vk:Int32, _ down:Bool) {
        if down {
            guard keys.insert(vk).inserted else { return }
        } else if keys.remove(vk) == nil { return }
        var flags: Int32 = vk & 0x100 == 0 ? 0 : MODIFIER_EXTENDED
        for item in keys {
            switch item & 255 {
            case 0xa0,0xa1: flags |= MODIFIER_SHIFT
            case 0xa2,0xa3: flags |= MODIFIER_CTRL
            case 0xa4,0xa5: flags |= MODIFIER_ALT
            default: break
            }
        }
        post(.key(Int16(truncatingIfNeeded:0x8000 | (vk & 0xff)),down,Int8(flags)))
    }

    func modifiers(_ e:NSEvent) {
        if e.modifierFlags.contains(.command) { release(); return }
        switch e.keyCode {
        case 57: key(57,true); key(57,false)
        case 56,60,58,61,59,62:
            let vk = desk_virtual_key(Int32(e.keyCode))
            let group: NSEvent.ModifierFlags = [56,60].contains(e.keyCode) ? .shift :
                ([58,61].contains(e.keyCode) ? .option : .control)
            change(vk,e.modifierFlags.contains(group) && !keys.contains(vk))
        default: break
        }
    }
    func button(_ number:Int, _ down:Bool) {
        let codes = [BUTTON_LEFT,BUTTON_RIGHT,BUTTON_MIDDLE,BUTTON_X1,BUTTON_X2]
        guard codes.indices.contains(number) else { return }
        let code = codes[number]
        if down {
            guard buttons.insert(code).inserted else { return }
        } else if buttons.remove(code) == nil { return }
        post(.button(code,down))
    }

    private func whole(_ accumulator:inout Double) -> Int16 {
        let value = max(-32767,min(32767,accumulator.rounded(.towardZero)))
        accumulator.formTruncatingRemainder(dividingBy:1)
        return Int16(value)
    }
    func move(x:Double, y:Double) {
        dx += x; dy += y
        let x = whole(&dx), y = whole(&dy)
        if x != 0 || y != 0 { post(.relative(x,y)) }
    }
    func locate(_ p:CGPoint, rect:CGRect, size:CGSize) {
        guard !rect.isEmpty, size.width > 0, size.height > 0 else { return }
        let x = min(size.width-1,max(0,(p.x-rect.minX)/rect.width * size.width))
        let y = min(size.height-1,max(0,(p.y-rect.minY)/rect.height * size.height))
        post(.absolute(Int16(x),Int16(y),Int16(size.width),Int16(size.height)))
    }
    func scroll(_ dy:Double) {
        wheel += dy
        let value = whole(&wheel)
        if value != 0 { post(.wheel(value)) }
    }
    func release() {
        for vk in Array(keys) { change(vk,false) }
        for button in buttons { post(.button(button,false)) }
        buttons.removeAll()
        dx = 0; dy = 0; wheel = 0
    }
}

// An already connected extended controller is forwarded only to the focused
// window. No input driver is installed or configured on the Windows machine.
@MainActor final class GamePad {
    private var gamepad: GCExtendedGamepad?
    private var focused = false
    func activate() {
        guard !focused, let pad = GCController.controllers().compactMap(\.extendedGamepad).first else { return }
        if gamepad !== pad {
            release()
            LiSendControllerArrivalEvent(0,1,UInt8(LI_CTYPE_XBOX),UInt32(0xffff),UInt16(LI_CCAP_ANALOG_TRIGGERS))
        }
        gamepad = pad
        focused = true
        pad.valueChangedHandler = { [weak self] pad,_ in
            Task { @MainActor [weak self] in
                guard let self, self.focused, self.gamepad === pad else { return }
                self.update(pad)
            }
        }
        update(pad)
    }
    func check() {
        if let gamepad, !GCController.controllers().contains(where:{$0.extendedGamepad === gamepad}) { release() }
        activate()
    }
    // Losing focus must neutralize the pad, not unplug it mid-game.
    func suspend() {
        guard let gamepad, focused else { return }
        focused = false
        gamepad.valueChangedHandler = nil
        LiSendMultiControllerEvent(0,1,0,0,0,0,0,0,0)
    }
    func release() {
        guard let gamepad else { return }
        focused = false
        gamepad.valueChangedHandler = nil
        LiSendMultiControllerEvent(0,0,0,0,0,0,0,0,0)
        self.gamepad = nil
    }
    private func update(_ p:GCExtendedGamepad) {
        let buttons: [(GCControllerButtonInput?,Int32)] = [
            (p.buttonA,A_FLAG),(p.buttonB,B_FLAG),(p.buttonX,X_FLAG),(p.buttonY,Y_FLAG),
            (p.leftShoulder,LB_FLAG),(p.rightShoulder,RB_FLAG),
            (p.dpad.up,UP_FLAG),(p.dpad.down,DOWN_FLAG),(p.dpad.left,LEFT_FLAG),(p.dpad.right,RIGHT_FLAG),
            (p.leftThumbstickButton,LS_CLK_FLAG),(p.rightThumbstickButton,RS_CLK_FLAG),
            (p.buttonMenu,PLAY_FLAG),(p.buttonOptions,BACK_FLAG)
        ]
        var mask: Int32 = 0
        for (button,value) in buttons where button?.isPressed == true { mask |= value }
        func axis(_ input:GCControllerAxisInput) -> Int16 { Int16(clamping:Int(input.value*32767)) }
        func trigger(_ input:GCControllerButtonInput) -> UInt8 { UInt8(clamping:Int(input.value*255)) }
        LiSendMultiControllerEvent(0,1,mask,trigger(p.leftTrigger),trigger(p.rightTrigger),
                                   axis(p.leftThumbstick.xAxis),axis(p.leftThumbstick.yAxis),
                                   axis(p.rightThumbstick.xAxis),axis(p.rightThumbstick.yAxis))
    }
}
