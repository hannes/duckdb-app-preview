// QA: which ways of driving and observing another app this process is allowed (asks nothing).
import ApplicationServices
import CoreGraphics
print("accessibility trusted: \(AXIsProcessTrusted())")
print("post events: \(CGPreflightPostEventAccess())")
print("listen events: \(CGPreflightListenEventAccess())")
print("screen capture: \(CGPreflightScreenCaptureAccess())")
print("screens: \(CGDisplayPixelsWide(CGMainDisplayID()))x\(CGDisplayPixelsHigh(CGMainDisplayID()))")
var count: UInt32 = 0
CGGetActiveDisplayList(0, nil, &count)
print("displays: \(count)")
