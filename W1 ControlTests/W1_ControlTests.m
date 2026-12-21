//
//  W1_ControlTests.m
//  W1 ControlTests
//
//  Created by Jason Kingan on 9/22/15.
//  Copyright © 2015 Jason Kingan, KG7NUX. All rights reserved.
//

#import <XCTest/XCTest.h>

#include <poll.h>
#include <termios.h>
#include <util.h>

#import "WODisplayModel.h"
#import "WOResponseHandler.h"
#import "WOSerialControl.h"

static NSString * kSerialPortDefault = @"kSerialPort";

@interface WOSerialControl (Testing)
-(BOOL)closeSerialPort;
-(void)serialPortsChanged;
-(BOOL)isVersionResponse:(NSString *)response;
@end

#pragma mark Fake Serial Device

// The far end of a pseudo-terminal, answering single character commands like a serial device would
@interface WOFakeDevice : NSObject
{
    int _master;
    int _slave;
    BOOL _stopped;
    NSCountedSet * _received;
    dispatch_semaphore_t _finished;
}
@property (nonatomic, readonly) NSString * path;
@property (atomic, copy) NSDictionary * replies;

-(id)initWithReplies:(NSDictionary *)replies;
-(NSUInteger)countOf:(NSString *)command;
-(void)unplug;
@end

@implementation WOFakeDevice

+(NSDictionary *)w1Replies
{
    return @{ @"V" : @"V1.23;", @"F" : @"F10.0;", @"R" : @"R01.0;", @"B" : @"B200;", @"C" : @"C100;",
              @"X" : @"XPAFMS;", @"0" : @"A0;" };
}

-(id)initWithReplies:(NSDictionary *)replies
{
    self = [super init];

    char name[PATH_MAX];
    struct termios settings;

    if(openpty(&_master, &_slave, name, NULL, NULL) != 0) {
        return nil;
    }

    tcgetattr(_slave, &settings);
    cfmakeraw(&settings);
    tcsetattr(_slave, TCSANOW, &settings);

    _path = [NSString stringWithUTF8String:name];
    _replies = [replies copy];
    _received = [NSCountedSet set];
    _finished = dispatch_semaphore_create(0);

    NSThread * thread = [[NSThread alloc] initWithTarget:self selector:@selector(run) object:nil];
    thread.qualityOfService = NSQualityOfServiceUserInteractive;
    [thread start];

    return self;
}

-(BOOL)isStopped
{
    @synchronized(self) {
        return _stopped;
    }
}

-(void)run
{
    while(![self isStopped]) {
        @autoreleasepool {
            struct pollfd descriptor = { _master, POLLIN, 0 };
            char c;

            if(poll(&descriptor, 1, 10) <= 0 || read(_master, &c, 1) != 1) {
                continue;
            }

            NSString * command = [NSString stringWithFormat:@"%c", c];

            @synchronized(self) {
                [_received addObject:command];
            }

            const char * reply = [self.replies[command] UTF8String];

            if(reply) {
                write(_master, reply, strlen(reply));
            }
        }
    }

    close(_master);
    close(_slave);
    dispatch_semaphore_signal(_finished);
}

-(NSUInteger)countOf:(NSString *)command
{
    @synchronized(self) {
        return [_received countForObject:command];
    }
}

-(void)unplug
{
    @synchronized(self) {
        if(_stopped) {
            return;
        }
        _stopped = YES;
    }

    dispatch_semaphore_wait(_finished, DISPATCH_TIME_FOREVER);
}

@end

#pragma mark Tests

@interface W1_ControlTests : XCTestCase
{
    WOSerialControl * _serialControl;
    WODisplayModel * _displayModel;
    WOResponseHandler * _responseHandler;
    NSMutableArray * _devices;
}
@end

@implementation W1_ControlTests

-(void)setUp
{
    [super setUp];

    [[NSUserDefaults standardUserDefaults] removeObjectForKey:kSerialPortDefault];

    _devices = [NSMutableArray array];
    _serialControl = [[WOSerialControl alloc] init];
    _displayModel = [[WODisplayModel alloc] init];
    _responseHandler = [[WOResponseHandler alloc] init];

    _displayModel.serialControl = _serialControl;
    _responseHandler.displayModel = _displayModel;
    _responseHandler.serialControl = _serialControl;
}

-(void)tearDown
{
    // Stops the polling and timeouts so nothing carries over into the next test
    [[NSNotificationCenter defaultCenter] postNotificationName:kWOSerialControlDisconnectedNotification object:nil];
    [_serialControl closeSerialPort];
    [NSObject cancelPreviousPerformRequestsWithTarget:_serialControl];

    _displayModel.serialControl = nil;
    _responseHandler = nil;
    _displayModel = nil;
    _serialControl = nil;

    for(WOFakeDevice * device in _devices) {
        [device unplug];
    }

    [[NSUserDefaults standardUserDefaults] removeObjectForKey:kSerialPortDefault];

    [super tearDown];
}

#pragma mark Helpers

-(WOFakeDevice *)deviceWithReplies:(NSDictionary *)replies
{
    WOFakeDevice * device = [[WOFakeDevice alloc] initWithReplies:replies];
    XCTAssertNotNil(device);
    [_devices addObject:device];
    return device;
}

-(WOFakeDevice *)w1
{
    return [self deviceWithReplies:[WOFakeDevice w1Replies]];
}

-(void)runFor:(NSTimeInterval)seconds
{
    [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:seconds]];
}

-(BOOL)wait:(NSTimeInterval)seconds until:(BOOL (^)(void))condition
{
    NSDate * limit = [NSDate dateWithTimeIntervalSinceNow:seconds];

    while(!condition()) {
        if([limit timeIntervalSinceNow] < 0) {
            return NO;
        }
        [self runFor:0.01];
    }

    return YES;
}

-(BOOL)waitForConnection:(NSTimeInterval)seconds
{
    return [self wait:seconds until:^BOOL { return self->_displayModel.isConnected; }];
}

-(void)receive:(NSString *)response
{
    [[NSNotificationCenter defaultCenter] postNotificationName:kWOCommandResponseReceived object:response];
}

#pragma mark Responses

-(void)testPowerResponses
{
    [self receive:@"F12.5;"];
    [self receive:@"R01.5;"];

    XCTAssertEqualWithAccuracy([_displayModel.forwardValue floatValue], 12.5, 0.001);
    XCTAssertEqualWithAccuracy([_displayModel.reverseValue floatValue], 1.5, 0.001);
}

-(void)testRangesAreIndependent
{
    [self receive:@"B300;"];
    [self receive:@"C100;"];

    XCTAssertEqualWithAccuracy([_displayModel.forwardMaxValue floatValue], 140, 0.001);
    XCTAssertEqualWithAccuracy([_displayModel.reverseMaxValue floatValue], 1.4, 0.001);
}

-(void)testMalformedResponsesAreIgnored
{
    [self receive:@"F12.5;"];
    [self receive:@"F99;"];
    [self receive:@"Q12.5;"];

    XCTAssertEqualWithAccuracy([_displayModel.forwardValue floatValue], 12.5, 0.001);
}

-(void)testUserSettings
{
    [self receive:@"XPAFMS;"];

    XCTAssertEqual(_displayModel.ledType, 1);
    XCTAssertEqual(_displayModel.serialType, 0);
    XCTAssertEqual(_displayModel.ledDecayRate, 2);
    XCTAssertEqual(_displayModel.rangeDropRate, 1);
}

#pragma mark Display Values

-(void)testMidpointKeepsFraction
{
    _displayModel.forwardMaxValue = @1.4f;
    _displayModel.reverseMaxValue = @1.4f;

    NSString * midpoint = _displayModel.forwardMidLabel;
    XCTAssertEqualObjects(midpoint, _displayModel.reverseMidLabel);

    _displayModel.forwardMaxValue = @0.7f;
    XCTAssertEqualObjects(midpoint, _displayModel.forwardMaxLabel);
}

-(void)checkForward:(float)forward reverse:(float)reverse swr:(float)swr label:(NSString *)label
{
    _displayModel.forwardValue = [NSNumber numberWithFloat:forward];
    _displayModel.reverseValue = [NSNumber numberWithFloat:reverse];

    XCTAssertEqualWithAccuracy([_displayModel.swrValue floatValue], swr, 0.01);
    XCTAssertEqualObjects(_displayModel.swrLabel, label);
}

-(void)testSwr
{
    [self checkForward:10 reverse:0 swr:1 label:@"1.0"];
    [self checkForward:9 reverse:1 swr:2 label:@"2.0"];
    [self checkForward:0 reverse:0 swr:0 label:@"N/A"];
    [self checkForward:0 reverse:1 swr:0 label:@"N/A"];
    [self checkForward:5 reverse:6 swr:0 label:@"N/A"];
    [self checkForward:5 reverse:5 swr:99.9 label:@">99.9"];
}

#pragma mark Connection

-(void)testConnects
{
    WOFakeDevice * w1 = [self w1];
    [_serialControl scanSerialPortListForW1:@[w1.path]];

    XCTAssertTrue([self waitForConnection:2]);
    XCTAssertEqualObjects(_displayModel.version, @"1.23");
    XCTAssertEqualObjects([[NSUserDefaults standardUserDefaults] stringForKey:kSerialPortDefault], w1.path);
    XCTAssertTrue([self wait:2 until:^BOOL { return [self->_displayModel.forwardValue floatValue] == 10; }]);
}

-(void)testScanningTwiceConnects
{
    NSArray * ports = @[[self w1].path];
    [_serialControl scanSerialPortListForW1:ports];
    [_serialControl scanSerialPortListForW1:ports];

    XCTAssertTrue([self waitForConnection:2]);
}

-(void)testRescanningDoesNotAddPolling
{
    WOFakeDevice * w1 = [self w1];

    for(int i = 0; i < 4; i++) {
        [_serialControl scanSerialPortListForW1:@[w1.path]];
        XCTAssertTrue([self waitForConnection:2]);
    }

    NSUInteger before = [w1 countOf:@"F"];
    [self runFor:2];
    NSUInteger polls = [w1 countOf:@"F"] - before;

    // One loop at the default quarter second interval is 8, four would be 32
    XCTAssertGreaterThan(polls, 0);
    XCTAssertLessThan(polls, 14);
}

-(void)testOtherDeviceIsSkipped
{
    WOFakeDevice * w1 = [self w1];
    WOFakeDevice * other = [self deviceWithReplies:@{ @"V" : @"?;ID017;VABCD;" }];

    // Ports are tried from the end of the list
    [_serialControl scanSerialPortListForW1:@[w1.path, other.path]];

    XCTAssertTrue([self waitForConnection:6]);
    XCTAssertEqual([other countOf:@"V"], 1);
    XCTAssertEqualObjects(_serialControl.serialPort, w1.path);
}

-(void)testVersionFormat
{
    for(NSString * valid in @[@"V1.00;", @"V1.23;", @"V9.99;"]) {
        XCTAssertTrue([_serialControl isVersionResponse:valid], @"%@", valid);
    }

    for(NSString * invalid in @[@"", @"V;", @"VABCD;", @"V0123;", @"V12.3;", @"V1.2;", @"V1.234;", @"V1,23;",
                                @"V1.2A;", @"V1.23", @"v1.23;", @"F1.23;", @"XV1.23;", @"V1.23;\n"]) {
        XCTAssertFalse([_serialControl isVersionResponse:invalid], @"%@", invalid);
    }
}

-(void)testSavedPortCanBeReselected
{
    WOFakeDevice * w1 = [self w1];
    NSString * path = [NSTemporaryDirectory() stringByAppendingPathComponent:[[NSUUID UUID] UUIDString]];

    // Launch with a saved port that isn't there
    [[NSUserDefaults standardUserDefaults] setObject:path forKey:kSerialPortDefault];
    _displayModel.serialControl = nil;
    _serialControl = [[WOSerialControl alloc] init];
    _displayModel.serialControl = _serialControl;
    _responseHandler.serialControl = _serialControl;

    XCTAssertTrue([self wait:2 until:^BOOL { return self->_serialControl.serialControlState == WOSerialControlDisconnected; }]);
    XCTAssertEqualObjects(_serialControl.serialPort, @"");
    XCTAssertEqualObjects([[NSUserDefaults standardUserDefaults] stringForKey:kSerialPortDefault], path);

    // Plug it in and select it again
    XCTAssertTrue([[NSFileManager defaultManager] createSymbolicLinkAtPath:path withDestinationPath:w1.path error:nil]);
    _serialControl.serialPort = path;

    XCTAssertTrue([self waitForConnection:2]);
    [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
}

-(void)testLateReplyBeforeVersion
{
    WOFakeDevice * w1 = [self deviceWithReplies:@{ @"V" : @"F10.0;V1.23;" }];
    [_serialControl scanSerialPortListForW1:@[w1.path]];

    XCTAssertTrue([self waitForConnection:2]);
    XCTAssertEqualObjects(_displayModel.version, @"1.23");
}

-(void)testOldTimeoutDoesNotAffectNextPort
{
    WOFakeDevice * first = [self deviceWithReplies:@{}];
    WOFakeDevice * second = [self deviceWithReplies:@{}];

    [_serialControl scanSerialPortListForW1:@[first.path]];
    [self runFor:2];
    [_serialControl scanSerialPortListForW1:@[second.path]];
    [self runFor:2];

    // The first port's three seconds are up, the second port's are not
    XCTAssertEqual(_serialControl.serialControlState, WOSerialControlScanning);
    XCTAssertEqualObjects(_serialControl.serialPort, second.path);
}

-(void)testUnpluggingDisconnects
{
    WOFakeDevice * w1 = [self w1];
    [_serialControl scanSerialPortListForW1:@[w1.path]];
    XCTAssertTrue([self waitForConnection:2]);

    [w1 unplug];

    XCTAssertTrue([self wait:5 until:^BOOL { return !self->_displayModel.isConnected; }]);
    XCTAssertEqual(_serialControl.serialControlState, WOSerialControlDisconnected);
}

-(void)testPortChangesAreObservable
{
    [self keyValueObservingExpectationForObject:_serialControl keyPath:@"serialPortList" handler:nil];
    [_serialControl serialPortsChanged];
    [self waitForExpectationsWithTimeout:1 handler:nil];
}

@end
