// VCamPreviewViewController.h -- In-app preview of the selected media with sound
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface VCamPreviewViewController : UIViewController

/// Plays (and loops) a video with its own audio, or shows a photo.
- (instancetype)initWithPath:(NSString *)path isVideo:(BOOL)isVideo title:(NSString *)title;

@end

NS_ASSUME_NONNULL_END
