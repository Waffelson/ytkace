#import <Foundation/Foundation.h>

// YouTube-only volume, 1.0 = 100%. Doesn't touch the phone's volume.
double YTKACEYouTubeVolume(void);
double YTKACEYouTubeVolumeMax(void);
void YTKACESetYouTubeVolume(double level);
// Lowers YouTube's own sound by this factor (1.0 = unchanged, 0.0 = silent), on
// top of the level above and whether or not the volume gesture is on. The
// translation uses it to keep the original quiet.
void YTKACEYouTubeVolumeSetDuck(double factor);
// A player the YouTube volume level must leave alone (the translated voice).
void YTKACEYouTubeVolumeIgnore(id player);
void YTKACEInstallYouTubeVolumeHooks(void);
