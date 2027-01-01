#import <Foundation/Foundation.h>
// Prefs.m includes the original source manager schema, which expects the optional Cylinder tweak.
// NotifyToislandApp does not ship Cylinder, so provide an empty choice list for that unused row.
NSArray<NSString *> *jinsb_cylinder_options(void) { return @[]; }
