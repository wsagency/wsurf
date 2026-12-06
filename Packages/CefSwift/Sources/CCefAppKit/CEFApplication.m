// CefSwift — CEFApplication implementation.
//
// Mirrors the official cefsimple_capi sample (tests/cefsimple_capi/
// cefsimple_mac.m): sendEvent: wraps the handlingSendEvent flag, and
// terminate: routes through a registered handler so quitting closes CEF
// browsers cleanly before the application exits.

#import "CCefAppKit.h"
#import <string.h>

static CEFApplicationTerminateHandler g_terminate_handler = NULL;

static BOOL isCefBrowserHostView(NSView* _Nullable view) {
  if (view == nil) {
    return NO;
  }
  Class hostClass = NSClassFromString(@"CefBrowserHostView");
  return hostClass != Nil && [view isKindOfClass:hostClass];
}

@implementation CEFApplication {
  BOOL _handlingSendEvent;
}

+ (void)install {
  NSApplication* app = [CEFApplication sharedApplication];
  NSCAssert([app isKindOfClass:[CEFApplication class]],
            @"NSApp is %@, not CEFApplication. CEFApplication.install (or "
            @"CefRuntime.initialize) must run before anything else touches "
            @"NSApp — e.g. before NSApplicationMain or SwiftUI's App.main().",
            [app className]);
  (void)app;
}

+ (void)setTerminateHandler:(nullable CEFApplicationTerminateHandler)handler {
  g_terminate_handler = handler;
}

- (BOOL)isHandlingSendEvent {
  return _handlingSendEvent;
}

- (void)setHandlingSendEvent:(BOOL)handlingSendEvent {
  _handlingSendEvent = handlingSendEvent;
}

- (void)sendEvent:(NSEvent*)event {
  BOOL previous = _handlingSendEvent;
  _handlingSendEvent = YES;
  [super sendEvent:event];
  _handlingSendEvent = previous;
}

- (void)terminate:(id)sender {
  if (g_terminate_handler != NULL && !g_terminate_handler()) {
    // The handler deferred termination (e.g. CEF browsers are still closing).
    // It is responsible for calling -terminate: again when ready.
    return;
  }
  [super terminate:sender];
}

@end

void CEFDisarmBrowserHostView(NSView* _Nullable view) {
  if (!isCefBrowserHostView(view)) {
    return;
  }
  SEL setBrowser = NSSelectorFromString(@"setBrowser:");
  if (![view respondsToSelector:setBrowser]) {
    return;
  }
  NSMethodSignature* signature = [view methodSignatureForSelector:setBrowser];
  if (signature == nil || signature.numberOfArguments != 3) {
    return;
  }
  const char* returnType = [signature methodReturnType];
  const char* argType = [signature getArgumentTypeAtIndex:2];
  if (returnType == NULL || strcmp(returnType, "v") != 0 ||
      argType == NULL || strcmp(argType, "^v") != 0) {
    return;
  }
  void (*setter)(id, SEL, void*) = (void (*)(id, SEL, void*))[view methodForSelector:setBrowser];
  if (setter != NULL) {
    setter(view, setBrowser, NULL);
  }
}

BOOL CEFBrowserHostViewHasBrowser(NSView* _Nullable view) {
  if (!isCefBrowserHostView(view)) {
    return NO;
  }
  SEL getBrowser = NSSelectorFromString(@"browser");
  if (![view respondsToSelector:getBrowser]) {
    return NO;
  }
  NSMethodSignature* signature = [view methodSignatureForSelector:getBrowser];
  if (signature == nil || signature.numberOfArguments != 2) {
    return NO;
  }
  const char* returnType = [signature methodReturnType];
  if (returnType == NULL || strcmp(returnType, "^v") != 0) {
    return NO;
  }
  void* (*getter)(id, SEL) = (void* (*)(id, SEL))[view methodForSelector:getBrowser];
  return getter != NULL && getter(view, getBrowser) != NULL;
}
