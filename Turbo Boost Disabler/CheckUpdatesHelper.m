//
//  CheckUpdatesHelper.m
//  Turbo Boost Switcher Pro
//
//  Created by Rubén García Pérez on 18/09/16.
//  Copyright © 2016 Rubén García Pérez. All rights reserved.
//

#import "CheckUpdatesHelper.h"

#define CURRENT_VERSION 2130

@implementation CheckUpdatesHelper {
    
}

// Check for updates
- (void) checkUpdatesWithDelegate:(id <CheckUpdatesHelperDelegate>) _delegate {
    
    // Fork note: the upstream free build must not be offered here. Installing
    // it would replace this build and take the privileged helper away, which
    // would bring the password prompts straight back. Updates for this fork
    // are published as releases in its own repository.
    delegate = _delegate;
    [delegate updateNotAvailable];
}


// Error downloading file
- (void)connection:(NSURLConnection *)connection didFailWithError:(NSError *)error {
    [delegate errorCheckingUpdate];
}

// Start the download
- (void)connection:(NSURLConnection *)connection didReceiveResponse:(NSURLResponse *)response
{
    contents = [[NSMutableData alloc]init];
}

// Download data
- (void)connection:(NSURLConnection *)connection didReceiveData:(NSData *)data
{
    [contents appendData:data];
}


// Data download finished
- (void)connectionDidFinishLoading:(NSURLConnection *)connection
{
    NSString *versionContent = [[NSString alloc] initWithData:contents encoding:NSUTF8StringEncoding];
    
    int latestVersion = [versionContent intValue];
    
    if (latestVersion > CURRENT_VERSION) {
        [delegate updateAvailable];
    } else {
        [delegate updateNotAvailable];
    }
}



@end
