#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreImage/CoreImage.h>
#import <objc/runtime.h>
#import <substrate.h>
#import "MediaManager.h"

// ============================================================================
// MARK: - 全局状态
// ============================================================================

static BOOL g_vcamEnabled = NO;
static UIWindow *g_overlayWindow = nil;
static UIButton *g_floatButton = nil;

// 照片模式素材（优先级高于视频帧）
static NSData *g_fakeJPEG = nil;
static UIImage *g_fakeImage = nil;

// ============================================================================
// MARK: - 悬浮按钮 UI
// ============================================================================

@interface VCamFloatButton : UIButton
@property (nonatomic, assign) CGPoint initialCenter;
@end

@implementation VCamFloatButton
@end

// 关键：只让悬浮球可点，window 其余区域必须把触摸穿透给下层 App
@interface VCamOverlayWindow : UIWindow
@property (nonatomic, weak) UIView *exemptView;
@end

@implementation VCamOverlayWindow

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    // 有 present 出来的界面（ActionSheet / 相册选择器）时，恢复正常命中，
    // 否则这些弹层也会因为返回 nil 而点不动
    if (self.rootViewController.presentedViewController) {
        return [super hitTest:point withEvent:event];
    }
    UIView *exempt = self.exemptView;
    if (!exempt || exempt.hidden || exempt.alpha < 0.01) {
        return nil;
    }
    CGPoint local = [exempt convertPoint:point fromView:self];
    if ([exempt pointInside:local withEvent:event]) {
        return [super hitTest:point withEvent:event];
    }
    return nil;   // 返回 nil → 事件继续派发给下面真正的 App 窗口
}

@end

static void setupFloatButton(void);
static void handlePanGesture(UIPanGestureRecognizer *gesture);
static void handleTapGesture(UITapGestureRecognizer *gesture);

static void setupFloatButton() {
    if (g_floatButton) return;
    
    CGFloat btnSize = 50;
    CGRect screen = [UIScreen mainScreen].bounds;
    
    g_floatButton = [VCamFloatButton buttonWithType:UIButtonTypeSystem];
    // 放在屏幕右侧中部，避开导航栏右上角的“完成/关闭/更多”按钮
    g_floatButton.frame = CGRectMake(screen.size.width - btnSize - 10, screen.size.height * 0.30, btnSize, btnSize);
    g_floatButton.layer.cornerRadius = btnSize / 2.0;
    g_floatButton.layer.shadowColor = [UIColor blackColor].CGColor;
    g_floatButton.layer.shadowOffset = CGSizeMake(0, 2);
    g_floatButton.layer.shadowOpacity = 0.3;
    g_floatButton.layer.shadowRadius = 4;
    g_floatButton.backgroundColor = g_vcamEnabled 
        ? [UIColor colorWithRed:0.2 green:0.8 blue:0.4 alpha:0.9]
        : [UIColor colorWithRed:0.4 green:0.4 blue:0.4 alpha:0.9];
    
    [g_floatButton setTitle:@"📷" forState:UIControlStateNormal];
    g_floatButton.titleLabel.font = [UIFont systemFontOfSize:24];
    
    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] 
        initWithTarget:g_floatButton action:@selector(handlePan:)];
    [g_floatButton addGestureRecognizer:pan];
    
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] 
        initWithTarget:g_floatButton action:@selector(handleTap:)];
    [g_floatButton addGestureRecognizer:tap];
    
    UIViewController *rootVC = [[UIViewController alloc] init];
    rootVC.view.backgroundColor = [UIColor clearColor];
    [rootVC.view addSubview:g_floatButton];

    VCamOverlayWindow *win = [[VCamOverlayWindow alloc] initWithFrame:screen];
    win.exemptView = g_floatButton;
    win.windowLevel = UIWindowLevelAlert + 100;
    win.backgroundColor = [UIColor clearColor];
    win.rootViewController = rootVC;
    // iOS 13+ 必须绑定到当前活跃的 windowScene，否则可能出现 UI 卡死/事件异常
    if (@available(iOS 13.0, *)) {
        for (UIWindowScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if (scene.activationState == UISceneActivationStateForegroundActive) {
                win.windowScene = scene;
                break;
            }
        }
    }
    win.hidden = NO;
    g_overlayWindow = win;
    
    // Register selectors on the button class
    class_addMethod([g_floatButton class], @selector(handlePan:), 
                    (IMP)handlePanGesture, "v@:@");
    class_addMethod([g_floatButton class], @selector(handleTap:), 
                    (IMP)handleTapGesture, "v@:@");
}

static void handlePanGesture(UIPanGestureRecognizer *gesture) {
    UIView *btn = gesture.view;
    CGPoint translation = [gesture translationInView:btn.superview];
    btn.center = CGPointMake(btn.center.x + translation.x, btn.center.y + translation.y);
    [gesture setTranslation:CGPointZero inView:btn.superview];
    
    if (gesture.state == UIGestureRecognizerStateEnded) {
        CGRect screen = [UIScreen mainScreen].bounds;
        CGFloat x = btn.center.x < screen.size.width / 2 ? 35 : screen.size.width - 35;
        [UIView animateWithDuration:0.2 animations:^{
            btn.center = CGPointMake(x, btn.center.y);
        }];
    }
}

static UIViewController *findTopViewController(void) {
    UIViewController *topVC = nil;
    for (UIWindowScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if (scene.activationState == UISceneActivationStateForegroundActive) {
            for (UIWindow *w in scene.windows) {
                if (w.isKeyWindow) {
                    topVC = w.rootViewController;
                    break;
                }
            }
        }
    }
    while (topVC && topVC.presentedViewController) {
        topVC = topVC.presentedViewController;
    }
    return topVC;
}

@interface VCamImagePickerControllerDelegate : NSObject <UINavigationControllerDelegate, UIImagePickerControllerDelegate>
@end

@implementation VCamImagePickerControllerDelegate

- (void)imagePickerController:(UIImagePickerController *)picker 
        didFinishPickingMediaWithInfo:(NSDictionary<UIImagePickerControllerInfoKey, id> *)info {
    [picker dismissViewControllerAnimated:YES completion:nil];

    // ---- 分支 1：选了照片（推荐，无损、最省事） ----
    UIImage *pickedImage = info[UIImagePickerControllerOriginalImage];
    if (pickedImage) {
        g_fakeImage = pickedImage;
        g_fakeJPEG = UIImageJPEGRepresentation(pickedImage, 0.96);
        g_vcamEnabled = YES;
        [[MediaManager sharedManager] stop];
        if (g_floatButton) {
            g_floatButton.backgroundColor = [UIColor colorWithRed:0.2 green:0.8 blue:0.4 alpha:0.9];
        }
        return;
    }

    // ---- 分支 2：选了视频（预览层替换 / 直播类场景） ----
    NSURL *url = info[UIImagePickerControllerMediaURL];
    if (!url) return;
    
    NSURL *tempURL = [NSURL fileURLWithPath:[NSTemporaryDirectory() 
        stringByAppendingPathComponent:@"vcam_input.mp4"]];
    [[NSFileManager defaultManager] removeItemAtURL:tempURL error:nil];
    [[NSFileManager defaultManager] copyItemAtURL:url toURL:tempURL error:nil];
    
    [[MediaManager sharedManager] loadMediaFromURL:tempURL];
    g_vcamEnabled = YES;
    [[MediaManager sharedManager] start];
    if (g_floatButton) {
        g_floatButton.backgroundColor = [UIColor colorWithRed:0.2 green:0.8 blue:0.4 alpha:0.9];
    }
}

- (void)imagePickerControllerDidCancel:(UIImagePickerController *)picker {
    [picker dismissViewControllerAnimated:YES completion:nil];
}

@end

static VCamImagePickerControllerDelegate *g_pickerDelegate = nil;

static void handleTapGesture(UITapGestureRecognizer *gesture) {
    UIViewController *topVC = findTopViewController();
    // 优先用 overlay window 自己的 rootVC：层级最高，且不依赖目标 App 的 VC 结构
    UIViewController *presenter = g_overlayWindow.rootViewController ?: topVC;
    if (presenter.presentedViewController) presenter = presenter.presentedViewController;
    if (!presenter) return;
    
    NSString *asset = g_fakeJPEG.length ? @"照片素材已就绪"
                     : ([[MediaManager sharedManager] isRunning] ? @"视频素材已就绪" : @"未选择素材");
    UIAlertController *alert = [UIAlertController 
        alertControllerWithTitle:@"VCam" 
        message:[NSString stringWithFormat:@"%@ · %@", g_vcamEnabled ? @"虚拟相机已开启" : @"虚拟相机已关闭", asset]
        preferredStyle:UIAlertControllerStyleActionSheet];
    
    [alert addAction:[UIAlertAction actionWithTitle:@"选择照片（推荐）" 
        style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        
        UIImagePickerController *picker = [[UIImagePickerController alloc] init];
        picker.sourceType = UIImagePickerControllerSourceTypePhotoLibrary;
        picker.mediaTypes = @[@"public.image"];
        picker.delegate = g_pickerDelegate;
        [presenter presentViewController:picker animated:YES completion:nil];
    }]];

    [alert addAction:[UIAlertAction actionWithTitle:@"选择视频" 
        style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        
        if (![UIImagePickerController isSourceTypeAvailable:UIImagePickerControllerSourceTypeSavedPhotosAlbum]) {
            return;
        }
        UIImagePickerController *picker = [[UIImagePickerController alloc] init];
        picker.sourceType = UIImagePickerControllerSourceTypeSavedPhotosAlbum;
        picker.mediaTypes = @[@"public.movie"];
        picker.delegate = g_pickerDelegate;
        [presenter presentViewController:picker animated:YES completion:nil];
    }]];
    
    [alert addAction:[UIAlertAction actionWithTitle:g_vcamEnabled ? @"关闭虚拟相机" : @"开启虚拟相机" 
        style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
        g_vcamEnabled = !g_vcamEnabled;
        if (g_floatButton) {
            g_floatButton.backgroundColor = g_vcamEnabled 
                ? [UIColor colorWithRed:0.2 green:0.8 blue:0.4 alpha:0.9]
                : [UIColor colorWithRed:0.4 green:0.4 blue:0.4 alpha:0.9];
        }
        if (g_vcamEnabled) {
            [[MediaManager sharedManager] start];
        } else {
            [[MediaManager sharedManager] stop];
        }
    }]];
    
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    
    if (alert.popoverPresentationController) {
        alert.popoverPresentationController.sourceView = gesture.view;
        alert.popoverPresentationController.sourceRect = gesture.view.bounds;
    }

    [presenter presentViewController:alert animated:YES completion:nil];
}

// ============================================================================
// MARK: - Hook AVCaptureSession / Video Output
// ============================================================================

// 把当前媒体帧转成 JPEG，供拍照接口回灌
static NSData *VCamJPEGFromSampleBuffer(CMSampleBufferRef sb) {
    if (!sb) return nil;
    CVImageBufferRef pb = CMSampleBufferGetImageBuffer(sb);
    if (!pb) return nil;
    CIImage *ci = [CIImage imageWithCVPixelBuffer:pb];
    if (!ci) return nil;
    static CIContext *ctx = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        ctx = [CIContext contextWithOptions:nil];
    });
    CGImageRef cg = [ctx createCGImage:ci fromRect:ci.extent];
    if (!cg) return nil;
    UIImage *img = [UIImage imageWithCGImage:cg];
    CGImageRelease(cg);
    return UIImageJPEGRepresentation(img, 0.92);
}

// 透明代理：把 App 自己的 sampleBuffer delegate 包一层，喂假帧
@interface VCamDelegateProxy : NSObject
@property (nonatomic, strong) id target;
@end

@implementation VCamDelegateProxy

- (BOOL)respondsToSelector:(SEL)sel {
    if (sel == @selector(captureOutput:didOutputSampleBuffer:fromConnection:)) return YES;
    return [self.target respondsToSelector:sel];
}

- (NSMethodSignature *)methodSignatureForSelector:(SEL)sel {
    return [self.target methodSignatureForSelector:sel];
}

- (void)forwardInvocation:(NSInvocation *)inv {
    if (self.target) [inv invokeWithTarget:self.target];
}

- (void)captureOutput:(AVCaptureOutput *)output
    didOutputSampleBuffer:(CMSampleBufferRef)sampleBuffer
           fromConnection:(AVCaptureConnection *)connection {

    if (g_vcamEnabled && [[MediaManager sharedManager] isRunning]) {
        CMSampleBufferRef fake = [[MediaManager sharedManager] nextVideoFrame];
        if (fake) {
            if ([self.target respondsToSelector:_cmd]) {
                [self.target captureOutput:output didOutputSampleBuffer:fake fromConnection:connection];
            }
            CFRelease(fake);
            return;
        }
    }
    if ([self.target respondsToSelector:_cmd]) {
        [self.target captureOutput:output didOutputSampleBuffer:sampleBuffer fromConnection:connection];
    }
}

@end

static char kVCamProxyKey;

%group VCamHooks

%hook AVCaptureSession
- (void)startRunning { %orig; }
- (void)stopRunning { %orig; }
%end

%hook AVCaptureVideoDataOutput
- (void)setSampleBufferDelegate:(id<AVCaptureVideoDataOutputSampleBufferDelegate>)delegate
                          queue:(dispatch_queue_t)queue {
    if (delegate && ![delegate isKindOfClass:[VCamDelegateProxy class]]) {
        VCamDelegateProxy *proxy = [[VCamDelegateProxy alloc] init];
        proxy.target = delegate;
        objc_setAssociatedObject(self, &kVCamProxyKey, proxy, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        %orig((id<AVCaptureVideoDataOutputSampleBufferDelegate>)proxy, queue);
        return;
    }
    %orig;
}
%end

// 从 JPEG data 构造 CMSampleBuffer（供旧接口 AVCaptureStillImageOutput 回灌）
static CMSampleBufferRef VCamSampleBufferFromJPEG(NSData *jpeg, size_t width, size_t height) {
    if (!jpeg.length) return NULL;
    CMBlockBufferRef block = NULL;
    OSStatus st = CMBlockBufferCreateWithMemoryBlock(kCFAllocatorDefault, NULL, jpeg.length,
        kCFAllocatorDefault, NULL, 0, jpeg.length, 0, &block);
    if (st != kCMBlockBufferNoErr || !block) return NULL;
    CMBlockBufferReplaceDataBytes(jpeg.bytes, block, 0, jpeg.length);

    CMVideoFormatDescriptionRef fd = NULL;
    CMVideoFormatDescriptionCreate(kCFAllocatorDefault, kCMVideoCodecType_JPEG,
        (int32_t)(width ? width : 1280), (int32_t)(height ? height : 960), NULL, &fd);

    CMSampleTimingInfo timing = { kCMTimeInvalid, kCMTimeZero, kCMTimeInvalid };
    size_t sampleSize = jpeg.length;
    CMSampleBufferRef sb = NULL;
    CMSampleBufferCreate(kCFAllocatorDefault, block, true, NULL, NULL, fd,
        1, 1, &timing, 1, &sampleSize, &sb);

    if (fd) CFRelease(fd);
    if (block) CFRelease(block);
    return sb;
}

// 拍照出口 1：AVCapturePhoto 全系列取图接口（iOS 10+ 主流路径）
%hook AVCapturePhoto
- (NSData *)fileDataRepresentation {
    if (g_vcamEnabled && g_fakeJPEG.length) return g_fakeJPEG;
    NSData *real = %orig;
    if (g_vcamEnabled && [[MediaManager sharedManager] isRunning]) {
        CMSampleBufferRef sb = [[MediaManager sharedManager] nextVideoFrame];
        if (sb) {
            NSData *jpg = VCamJPEGFromSampleBuffer(sb);
            CFRelease(sb);
            if (jpg.length) return jpg;
        }
    }
    return real;
}

- (NSData *)fileDataRepresentationWithCustomizer:(id)customizer {
    if (g_vcamEnabled && g_fakeJPEG.length) return g_fakeJPEG;
    return %orig;
}

- (CGImageRef)CGImageRepresentation {
    if (g_vcamEnabled && g_fakeImage) {
        return CGImageRetain(g_fakeImage.CGImage);
    }
    return %orig;
}

- (CGImageRef)previewCGImageRepresentation {
    if (g_vcamEnabled && g_fakeImage) {
        return CGImageRetain(g_fakeImage.CGImage);
    }
    return %orig;
}
%end

// 拍照出口 2：旧接口（部分老 App / 第三方相机库仍在用）
%hook AVCaptureStillImageOutput
- (void)captureStillImageAsynchronouslyFromConnection:(AVCaptureConnection *)connection
                                    completionHandler:(void (^)(CMSampleBufferRef, NSError *))handler {
    if (g_vcamEnabled && g_fakeJPEG.length && handler) {
        size_t w = (size_t)(g_fakeImage.size.width * g_fakeImage.scale);
        size_t h = (size_t)(g_fakeImage.size.height * g_fakeImage.scale);
        CMSampleBufferRef sb = VCamSampleBufferFromJPEG(g_fakeJPEG, w, h);
        if (sb) {
            handler(sb, nil);
            CFRelease(sb);
            return;
        }
    }
    %orig;
}
%end

%hook AVCaptureVideoPreviewLayer
- (void)setSession:(AVCaptureSession *)session { %orig; }
%end

%end // VCamHooks group

// ============================================================================
// MARK: - Constructor
// ============================================================================

%ctor {
    @autoreleasepool {
        g_pickerDelegate = [[VCamImagePickerControllerDelegate alloc] init];
        
        NSString *bundleID = [[NSBundle mainBundle] bundleIdentifier];
        if (![bundleID isEqualToString:@"com.apple.springboard"]) {
            %init(VCamHooks);
        }
        
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), 
            dispatch_get_main_queue(), ^{
                @autoreleasepool {
                    setupFloatButton();
                }
            });
    }
}
