#import "VCamPromptViewController.h"
#import "../Shared/VCamConfig.h"

@implementation VCamPromptViewController {
    UITextView *_tv;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"店铺资料";
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    _tv = [[UITextView alloc] initWithFrame:CGRectZero];
    _tv.translatesAutoresizingMaskIntoConstraints = NO;
    _tv.font = [UIFont systemFontOfSize:14];
    _tv.autocorrectionType = UITextAutocorrectionTypeNo;
    _tv.text = [[VCamConfig shared] stringForKey:@"danmuShopPrompt"] ?: @"";
    [self.view addSubview:_tv];
    UILayoutGuide *g = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [_tv.topAnchor constraintEqualToAnchor:g.topAnchor],
        [_tv.leadingAnchor constraintEqualToAnchor:g.leadingAnchor],
        [_tv.trailingAnchor constraintEqualToAnchor:g.trailingAnchor],
        [_tv.bottomAnchor constraintEqualToAnchor:g.bottomAnchor],
    ]];
    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithTitle:@"保存" style:UIBarButtonItemStyleDone
                                        target:self action:@selector(save)];
}

- (void)save {
    NSString *t = [_tv.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    [[VCamConfig shared] setObject:(t.length ? t : nil) forKey:@"danmuShopPrompt"];
    [[VCamConfig shared] commit];
    [self.navigationController popViewControllerAnimated:YES];
}

@end
