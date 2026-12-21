//
//  WOSerialControl.m
//  W1 Control
//
//  Created by Jason Kingan on 9/22/15.
//  Copyright © 2015 Jason Kingan, KG7NUX. All rights reserved.
//

#import "WOSerialControl.h"
#import "WOResponseHandler.h"
#import "WOLogging.h"

#include <CoreFoundation/CoreFoundation.h>

#include <IOKit/IOKitLib.h>
#include <IOKit/serial/IOSerialKeys.h>
#include <IOKit/IOBSD.h>

#define RESPONSE_TIMEOUT 3

static NSString * kSerialPort = @"kSerialPort";

NSString * kWOSerialControlConnectedNotification = @"kWOSerialControlConnectedNotification";
NSString * kWOSerialControlDisconnectedNotification = @"kWOSerialControlDisconnectedNotification";
NSString * kWOSerialControlScanningNotification = @"kWOSerialControlScanningNotification";

@implementation WOSerialControl

#pragma mark Init/Dealloc

-(id)init
{
    self = [super init];

    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(dataAvailable:) name:NSFileHandleDataAvailableNotification object:nil];

    _commandQueue = [NSMutableArray arrayWithCapacity:10];

    [self setDisconnectedStatus];
    [self startWatchingSerialPorts];

    self.serialPort = [[NSUserDefaults standardUserDefaults] objectForKey:kSerialPort];

    if(!self.serialPort) {
        self.serialPort = @"";
    }

    return self;
}

-(void)dealloc
{
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [self stopWatchingSerialPorts];
    [self closeSerialPort];
}

#pragma mark Misc

-(void)setSerialPort:(NSString *)serialPort
{
    NSString * oldSerialPort = _serialPort;

    _serialPort = serialPort;

    if(!oldSerialPort) {
        oldSerialPort = @"";
    }

    if(!_serialPort) {
        _serialPort = @"";
    }

    if(0 != [_serialPort length] && ![oldSerialPort isEqualToString:_serialPort] && self.serialControlState != WOSerialControlScanning) {
        [self scanSerialPortListForW1:[NSArray arrayWithObject:_serialPort]];
    }
}

#pragma mark Command Queue Processing

-(BOOL)pushCommand:(NSString *)command
{
    if(nil == command || (self.serialControlState != WOSerialControlIdle && self.serialControlState != WOSerialControlWaiting)) {
        return false;
    }

    [_commandQueue insertObject:command atIndex:0];

    if(self.serialControlState == WOSerialControlIdle) {
        [self sendNextCommand];
    }

    return true;
}

-(NSString *)popCommand
{
    NSString * command = nil;

    if([_commandQueue count]) {
        command = [_commandQueue lastObject];
        [_commandQueue removeLastObject];
    }

    return command;
}

-(BOOL)sendNextCommand
{
    NSString * command = [self popCommand];

    if(command) {
        [self sendCommandDispatchResponse:command];
        return true;
    }

    return false;
}

-(void)flushCommandQueue
{
    [_commandQueue removeAllObjects];
}

#pragma mark Scan for W1 Devices

-(void)gotTestResponse:(NSString *)response
{
    [self flushCommandQueue];
    [self setConnectedStatus];
    [self dispatchResponse:response];
}

-(void)cancelCheckNextSerialPort
{
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(_checkNextSerialPort) object:nil];
}

-(void)checkNextSerialPort
{
    // Only one check may be pending, otherwise a second one closes the port the first is still probing
    [self cancelCheckNextSerialPort];
    [self performSelector:@selector(_checkNextSerialPort) withObject:nil afterDelay:0];
}

-(void)_checkNextSerialPort
{
    if(0 == [_serialPortList count]) {
        WOLog(WOLOG_ANNOY, @"no more ports to check\n");
        [self setDisconnectedStatus];
        _serialPortList = nil;
        return;
    }

    self.serialPort = [_serialPortList lastObject];

    if(nil == self.serialPort) {
        _serialPortList = nil;
        return;
    }

    [_serialPortList removeLastObject];

    BOOL returnCode = [self openSerialPort:self.serialPort];

    if(returnCode) {
        // Try to get the version number
        [self sendCommand:@"V"];
        [_serialHandle waitForDataInBackgroundAndNotify];
    } else {
        // Forget the port so it can be selected again once it is available
        self.serialPort = nil;
        [self checkNextSerialPort];
    }
}

-(void)scanAllSerialPorts:(id)sender
{
    [self scanSerialPortListForW1:self.serialPortList];
}

-(void)scanSerialPortListForW1:(NSArray *)portList
{
    [self closeSerialPort];
    self.serialControlState = WOSerialControlScanning;
    [[NSNotificationCenter defaultCenter] postNotificationName:kWOSerialControlScanningNotification object:nil];

    _serialPortList = [NSMutableArray arrayWithArray:portList];

    [self checkNextSerialPort];
}

-(void)setConnectedStatus
{
    self.serialControlState = WOSerialControlIdle;
    [self flushCommandQueue];
    [[NSUserDefaults standardUserDefaults] setObject:self.serialPort forKey:kSerialPort];
    [[NSNotificationCenter defaultCenter] postNotificationName:kWOSerialControlConnectedNotification object:nil];
}

-(void)setDisconnectedStatus
{
    self.serialControlState = WOSerialControlDisconnected;
    [self flushCommandQueue];
    [[NSNotificationCenter defaultCenter] postNotificationName:kWOSerialControlDisconnectedNotification object:nil];

}

#pragma mark Serial Port Open and Configuration

-(BOOL)openSerialPort:(NSString *)port
{
    [self closeSerialPort];
    [self flushCommandQueue];

    WOLog(WOLOG_STATUS,@"opening port %@\n", port);

    int newDescriptor = open([port UTF8String], O_RDWR | O_NONBLOCK);

    if(newDescriptor < 0) {
        WOLog(WOLOG_STATUS, @"open of %@ returned -1, %s\n", self.serialPort, strerror(errno));
        return false;
    }

    self.serialPort = port;

    _serialDescriptor = newDescriptor;

    if(false == [self setupSerial]) {
        [self closeSerialPort];
        return false;
    }

    _serialHandle = [[NSFileHandle alloc] initWithFileDescriptor:_serialDescriptor closeOnDealloc:NO];

    return true;
}

-(void)cancelResponseTimeout
{
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(gotNoResponse) object:nil];
}

-(BOOL)closeSerialPort
{
    // A timeout belongs to the port being closed, don't let it fire on the next one
    [self cancelResponseTimeout];
    [self flushCommandQueue];
    if(_serialDescriptor || _serialHandle) {
        close(_serialDescriptor);
        _commandResponse = nil;
        _serialDescriptor = 0;
        _serialHandle = nil;

        return true;
    }

    return false;
}

-(BOOL)setupSerial
{
    cfmakeraw(&_serialSettings);

    _serialSettings.c_cc[VMIN] = 1;
    _serialSettings.c_cc[VTIME] = RESPONSE_TIMEOUT;
    _serialSettings.c_iflag = 0;
    _serialSettings.c_oflag = 0;
    _serialSettings.c_cflag |=  CS8;                // Select 8 data bits
    _serialSettings.c_iflag |= INPCK;

    cfsetispeed(&_serialSettings, B9600);
    cfsetospeed(&_serialSettings, B9600);
    cfsetspeed(&_serialSettings, B9600);

    if(tcsetattr(_serialDescriptor, TCSANOW, &_serialSettings) == -1) {
        WOLog(WOLOG_ERROR, @"tcsetattr on %@ returned -1, %s\n", self.serialPort, strerror(errno));
        return false;
    }

    return true;
}

#pragma mark Command Send/Receive

-(void)dispatchResponse:(NSString *)response
{
    [[NSNotificationCenter defaultCenter] postNotificationName:kWOCommandResponseReceived object:response];
}

-(BOOL)sendCommandDispatchResponse:(NSString *)command
{
    if(self.serialControlState != WOSerialControlIdle) {
        return false;
    }

    self.serialControlState = WOSerialControlWaiting;
    [self sendCommand:command];
    [_serialHandle waitForDataInBackgroundAndNotify];

    return true;
}

-(BOOL)sendCommand:(NSString *)command
{
    if(_serialDescriptor < 1 || [command length] != 1 || nil == _serialHandle) {
        WOLog(WOLOG_ANNOY, @"attempting to send command with no device open\n");
        return false;
    }

    WOLog(WOLOG_ANNOY, @"sending %@ to %@\n", command, self.serialPort);

    [self performSelector:@selector(gotNoResponse) withObject:nil afterDelay:RESPONSE_TIMEOUT];

    @try {
        [_serialHandle writeData:[command dataUsingEncoding:NSUTF8StringEncoding]];
    }
    @catch(NSException * e) {
        // The pending response timeout will handle the disconnect
        WOLog(WOLOG_ERROR, @"write to %@ failed, %@\n", self.serialPort, [e description]);
        return false;
    }

    return true;
}

// Returns false if nothing could be read, either because there is no data yet or the port is gone
-(BOOL)readAvailableData
{
    char buffer[256];
    ssize_t bytesRead = read(_serialDescriptor, buffer, sizeof(buffer));

    if(bytesRead < 0 && (errno == EAGAIN || errno == EINTR)) {
        return false;
    }

    if(bytesRead <= 0) {
        WOLog(WOLOG_ERROR, @"read from %@ returned %zd, %s\n", self.serialPort, bytesRead, bytesRead < 0 ? strerror(errno) : "end of file");
        [self connectionLost];
        return false;
    }

    if(nil == _commandResponse) {
        _commandResponse = [[NSMutableString alloc] initWithCapacity:100];
    }

    // Latin-1 accepts any byte, so line noise can't make the conversion fail
    [_commandResponse appendString:[[NSString alloc] initWithBytes:buffer length:bytesRead encoding:NSISOLatin1StringEncoding]];

    return true;
}

// Removes and returns the next complete response, or nil if there isn't one yet
-(NSString *)nextResponse
{
    NSRange r;

    while(_commandResponse && (r = [_commandResponse rangeOfString:@";"]).location != NSNotFound) {
        NSRange responseRange = NSMakeRange(0, r.location + 1);
        NSString * response = [_commandResponse substringWithRange:responseRange];
        [_commandResponse deleteCharactersInRange:responseRange];

        // No W1 response is less than three characters
        if([response length] >= 3) {
            return response;
        }
    }

    return nil;
}

// The W1 answers V with its firmware version as Vn.nn; such as V1.23;
-(BOOL)isVersionResponse:(NSString *)response
{
    return [response rangeOfString:@"\\AV[0-9]\\.[0-9]{2};\\z" options:NSRegularExpressionSearch].location != NSNotFound;
}

-(void)dataAvailable:(NSNotification *)dataNotification
{
    // Ignore late notifications from a port that has since been closed
    if(nil == _serialHandle || [dataNotification object] != _serialHandle) {
        return;
    }

    if([self readAvailableData]) {
        NSString * response;

        while((response = [self nextResponse])) {
            if(self.serialControlState != WOSerialControlScanning) {
                [self cancelResponseTimeout];
                [self dispatchResponse:response];
                self.serialControlState = WOSerialControlIdle;
                [self sendNextCommand];
                return;
            }

            if([self isVersionResponse:response]) {
                [self cancelResponseTimeout];
                [self gotTestResponse:response];
                return;
            }

            // Another device, or a late reply to an earlier command. Keep listening until the timeout.
            WOLog(WOLOG_STATUS, @"ignoring %@ from %@ while looking for a W1\n", response, self.serialPort);
        }
    }

    [_serialHandle waitForDataInBackgroundAndNotify];
}

-(void)gotNoResponse
{
    WOLog(WOLOG_ANNOY, @"received no response from %@ after %d seconds\n", self.serialPort, RESPONSE_TIMEOUT);
    [self connectionLost];
}

-(void)connectionLost
{
    self.serialPort = nil;
    [self closeSerialPort];
    if(self.serialControlState == WOSerialControlScanning) {
        [self checkNextSerialPort];
    } else {
        [self setDisconnectedStatus];
    }
}

#pragma mark Serial Port Lister

static void releaseAllObjects(io_iterator_t iterator)
{
    io_object_t object;

    while((object = IOIteratorNext(iterator))) {
        IOObjectRelease(object);
    }
}

static void serialPortsChangedCallback(void * refcon, io_iterator_t iterator)
{
    // The iterator has to be emptied before it will notify again
    releaseAllObjects(iterator);
    [(__bridge WOSerialControl *)refcon serialPortsChanged];
}

-(void)serialPortsChanged
{
    [self willChangeValueForKey:@"serialPortList"];
    [self didChangeValueForKey:@"serialPortList"];
}

-(CFMutableDictionaryRef)createSerialMatchingDictionary CF_RETURNS_RETAINED
{
    CFMutableDictionaryRef classesToMatch = IOServiceMatching(kIOSerialBSDServiceValue);

    if(classesToMatch) {
        CFDictionarySetValue(classesToMatch, CFSTR(kIOSerialBSDTypeKey),
                             CFSTR(kIOSerialBSDRS232Type));
    }

    return classesToMatch;
}

-(io_iterator_t)watchForSerialPorts:(const io_name_t)notificationType
{
    CFMutableDictionaryRef classesToMatch = [self createSerialMatchingDictionary];
    io_iterator_t iterator = IO_OBJECT_NULL;

    if(NULL == classesToMatch) {
        return IO_OBJECT_NULL;
    }

    // Consumes the reference to classesToMatch
    kern_return_t kernResult = IOServiceAddMatchingNotification(_portNotifications, notificationType, classesToMatch,
                                                                serialPortsChangedCallback, (__bridge void *)self, &iterator);

    if(kernResult != KERN_SUCCESS) {
        WOLog(WOLOG_ERROR, @"unable to watch for serial port changes, %d\n", kernResult);
        return IO_OBJECT_NULL;
    }

    releaseAllObjects(iterator);

    return iterator;
}

-(void)startWatchingSerialPorts
{
    _portNotifications = IONotificationPortCreate(kIOMainPortDefault);

    if(NULL == _portNotifications) {
        return;
    }

    // Default mode only, so the port menu doesn't change while it is open
    CFRunLoopAddSource(CFRunLoopGetMain(), IONotificationPortGetRunLoopSource(_portNotifications), kCFRunLoopDefaultMode);

    _portsAddedIterator = [self watchForSerialPorts:kIOFirstMatchNotification];
    _portsRemovedIterator = [self watchForSerialPorts:kIOTerminatedNotification];
}

-(void)stopWatchingSerialPorts
{
    if(_portsAddedIterator) {
        IOObjectRelease(_portsAddedIterator);
        _portsAddedIterator = IO_OBJECT_NULL;
    }

    if(_portsRemovedIterator) {
        IOObjectRelease(_portsRemovedIterator);
        _portsRemovedIterator = IO_OBJECT_NULL;
    }

    if(_portNotifications) {
        IONotificationPortDestroy(_portNotifications);
        _portNotifications = NULL;
    }
}

-(kern_return_t)createSerialIterator:(io_iterator_t *)serialIterator
{
    *serialIterator = IO_OBJECT_NULL;

    CFMutableDictionaryRef classesToMatch = [self createSerialMatchingDictionary];

    if(NULL == classesToMatch) {
        return KERN_FAILURE;
    }

    // Consumes the reference to classesToMatch
    return IOServiceGetMatchingServices(kIOMainPortDefault, classesToMatch, serialIterator);
}

-(NSString *)getRegistryString:(io_object_t)sObj withPropName:(const char *)propName
{
    static char resultStr[256];
    NSString * nameCFstring;

    resultStr[0] = 0;
    CFStringRef strRef = CFStringCreateWithCString(kCFAllocatorDefault, propName, kCFStringEncodingASCII);

    nameCFstring = CFBridgingRelease(IORegistryEntryCreateCFProperty(sObj,
                                                                     strRef,
                                                                     kCFAllocatorDefault, 0));

    CFRelease(strRef);

    return nameCFstring;
}

-(NSArray *)serialPortList
{
    io_iterator_t theSerialIterator;
    io_object_t theObject;

    if([self createSerialIterator:&theSerialIterator] != KERN_SUCCESS) {
        return nil;
    }

    NSMutableArray * array = [NSMutableArray arrayWithCapacity:10];

    while((theObject = IOIteratorNext(theSerialIterator))) {
        NSString * device = [self getRegistryString:theObject withPropName:kIOCalloutDeviceKey];
        if(device) {
            [array addObject:device];
        }
        IOObjectRelease(theObject);
    }

    IOObjectRelease(theSerialIterator);

    return array;
}


@end
