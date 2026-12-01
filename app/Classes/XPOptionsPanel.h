#import <UIKit/UIKit.h>

@interface XPOptionsPanel : UIView

@property (nonatomic, copy) NSArray *audioTracks;
@property (nonatomic, copy) NSArray *subtitleTracks;
@property (nonatomic, copy) NSArray *qualityTitles;
@property (nonatomic, assign) NSInteger selectedAudioIndex;
@property (nonatomic, assign) NSInteger selectedSubtitleIndex;
@property (nonatomic, assign) NSInteger selectedQualityIndex;
@property (nonatomic, assign) NSInteger selectedAspectIndex;
@property (nonatomic, assign) float playbackRate;
@property (nonatomic, copy) NSString *informationText;
@property (nonatomic, assign) BOOL relayActive;
@property (nonatomic, copy) NSString *relayStatusText;

@property (nonatomic, copy) void (^relayHandler)(void);
@property (nonatomic, copy) void (^audioSelectionHandler)(NSInteger index);
@property (nonatomic, copy) void (^subtitleSelectionHandler)(NSInteger index);
@property (nonatomic, copy) void (^qualitySelectionHandler)(NSInteger index);
@property (nonatomic, copy) void (^aspectSelectionHandler)(NSInteger index);
@property (nonatomic, copy) void (^rateSelectionHandler)(float rate);
@property (nonatomic, copy) void (^closeHandler)(void);

@end
