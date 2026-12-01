//
//  XPRelayClient.m
//

#import "XPRelayClient.h"

#import <arpa/inet.h>
#import <errno.h>
#import <fcntl.h>
#import <ifaddrs.h>
#import <math.h>
#import <net/if.h>
#import <netinet/in.h>
#import <string.h>
#import <sys/socket.h>
#import <unistd.h>

static NSString *const XPRelayHostKey = @"xp.relay.host";
static NSString *const XPRelayPortKey = @"xp.relay.port";
static NSString *const XPRelayNameKey = @"xp.relay.name";
static const uint16_t XPRelayDiscoveryPort = 8765;
static const NSUInteger XPRelayRequestPort = 8765;
static const NSTimeInterval XPRelayDiscoveryWindow = 2.2;
static const NSTimeInterval XPRelayHealthTimeout = 2.5;
static const NSTimeInterval XPRelaySessionTimeout = 35.0;

@implementation XPRelayClient

+ (NSDictionary *)cachedRelay
{
  NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
  NSString *host = [defaults stringForKey:XPRelayHostKey];
  if (host.length == 0) {
    return nil;
  }
  NSInteger port = [defaults integerForKey:XPRelayPortKey];
  if (port <= 0 || port > 65535) {
    port = (NSInteger)XPRelayRequestPort;
  }
  NSString *name = [defaults stringForKey:XPRelayNameKey];
  return @{ @"host" : host,
            @"port" : @(port),
            @"name" : name.length > 0 ? name : host };
}

+ (void)rememberRelay:(NSDictionary *)relay
{
  NSString *host = relay[@"host"];
  if (![host isKindOfClass:[NSString class]] || host.length == 0) {
    return;
  }
  NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
  [defaults setObject:host forKey:XPRelayHostKey];
  [defaults setInteger:[relay[@"port"] integerValue] forKey:XPRelayPortKey];
  NSString *name = relay[@"name"];
  if ([name isKindOfClass:[NSString class]] && name.length > 0) {
    [defaults setObject:name forKey:XPRelayNameKey];
  }
}

+ (NSString *)baseAddressForRelay:(NSDictionary *)relay
{
  NSString *host = relay[@"host"];
  if (![host isKindOfClass:[NSString class]] || host.length == 0) {
    return nil;
  }
  NSInteger port = [relay[@"port"] integerValue];
  if (port <= 0 || port > 65535) {
    port = (NSInteger)XPRelayRequestPort;
  }
  if ([host rangeOfString:@":"].location != NSNotFound &&
      [host rangeOfString:@"["].location == NSNotFound) {
    host = [NSString stringWithFormat:@"[%@]", host];
  }
  return [NSString stringWithFormat:@"http://%@:%ld", host, (long)port];
}

+ (void)discoverWithCompletion:(void (^)(NSDictionary *, NSError *))completion
{
  dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
    NSDictionary *found = [self probeDiscovery];
    if (found == nil) {
      NSDictionary *cached = [self cachedRelay];
      if (cached != nil && [self isRelayReachable:cached]) {
        found = cached;
      }
    }
    dispatch_async(dispatch_get_main_queue(), ^{
      if (completion == nil) {
        return;
      }
      if (found != nil) {
        [self rememberRelay:found];
        completion(found, nil);
        return;
      }
      NSError *error = [NSError errorWithDomain:@"XPRelayClient"
                                           code:1
                                       userInfo:@{ NSLocalizedDescriptionKey :
                                                     @"No se encontro el Reproductor 2 en la red" }];
      completion(nil, error);
    });
  });
}

+ (NSArray *)broadcastAddresses
{
  NSMutableArray *addresses = [NSMutableArray array];
  [addresses addObject:@"255.255.255.255"];
  struct ifaddrs *interfaces = NULL;
  if (getifaddrs(&interfaces) != 0) {
    return addresses;
  }
  for (struct ifaddrs *item = interfaces; item != NULL; item = item->ifa_next) {
    if (item->ifa_addr == NULL || item->ifa_netmask == NULL) {
      continue;
    }
    if (item->ifa_addr->sa_family != AF_INET) {
      continue;
    }
    if ((item->ifa_flags & IFF_UP) == 0 || (item->ifa_flags & IFF_LOOPBACK) != 0) {
      continue;
    }
    if ((item->ifa_flags & IFF_BROADCAST) == 0) {
      continue;
    }
    struct sockaddr_in *address = (struct sockaddr_in *)item->ifa_addr;
    struct sockaddr_in *mask = (struct sockaddr_in *)item->ifa_netmask;
    uint32_t host = ntohl(address->sin_addr.s_addr);
    uint32_t netmask = ntohl(mask->sin_addr.s_addr);
    if ((host & netmask) == 0 || netmask == 0) {
      continue;
    }
    uint32_t broadcast = (host & netmask) | (~netmask);
    char text[INET_ADDRSTRLEN];
    struct in_addr value;
    value.s_addr = htonl(broadcast);
    if (inet_ntop(AF_INET, &value, text, sizeof(text)) != NULL) {
      NSString *candidate = [NSString stringWithUTF8String:text];
      if (candidate.length > 0 && ![addresses containsObject:candidate]) {
        [addresses addObject:candidate];
      }
    }
  }
  freeifaddrs(interfaces);
  return addresses;
}

+ (NSDictionary *)probeDiscovery
{
  int socketHandle = socket(AF_INET, SOCK_DGRAM, 0);
  if (socketHandle < 0) {
    return nil;
  }
  int enabled = 1;
  setsockopt(socketHandle, SOL_SOCKET, SO_BROADCAST, &enabled, sizeof(enabled));
  int flags = fcntl(socketHandle, F_GETFL, 0);
  if (flags >= 0) {
    fcntl(socketHandle, F_SETFL, flags | O_NONBLOCK);
  }

  const char *probe = "XUPERRELAY";
  size_t probeLength = strlen(probe);
  NSArray *targets = [self broadcastAddresses];
  for (NSString *target in targets) {
    struct sockaddr_in destination;
    memset(&destination, 0, sizeof(destination));
    destination.sin_family = AF_INET;
    destination.sin_port = htons(XPRelayDiscoveryPort);
    if (inet_pton(AF_INET, target.UTF8String, &destination.sin_addr) != 1) {
      continue;
    }
    sendto(socketHandle, probe, probeLength, 0,
           (struct sockaddr *)&destination, sizeof(destination));
  }

  NSDictionary *result = nil;
  NSTimeInterval deadline = [[NSDate date] timeIntervalSince1970] + XPRelayDiscoveryWindow;
  char buffer[1500];
  while ([[NSDate date] timeIntervalSince1970] < deadline) {
    struct sockaddr_in source;
    socklen_t sourceLength = sizeof(source);
    ssize_t length = recvfrom(socketHandle, buffer, sizeof(buffer), 0,
                              (struct sockaddr *)&source, &sourceLength);
    if (length > 0) {
      NSData *data = [NSData dataWithBytes:buffer length:(NSUInteger)length];
      id object = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
      if ([object isKindOfClass:[NSDictionary class]] &&
          [((NSDictionary *)object)[@"app"] isEqualToString:@"xuperrelay"]) {
        char text[INET_ADDRSTRLEN];
        if (inet_ntop(AF_INET, &source.sin_addr, text, sizeof(text)) != NULL) {
          NSDictionary *payload = (NSDictionary *)object;
          NSInteger port = [payload[@"port"] integerValue];
          if (port <= 0 || port > 65535) {
            port = (NSInteger)XPRelayRequestPort;
          }
          NSString *host = [NSString stringWithUTF8String:text];
          NSString *name = payload[@"name"];
          result = @{ @"host" : host ?: @"",
                      @"port" : @(port),
                      @"name" : [name isKindOfClass:[NSString class]] && name.length > 0 ? name : (host ?: @"") };
          break;
        }
      }
    } else if (length < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
      break;
    }
    usleep(40000);
  }
  close(socketHandle);
  return result;
}

+ (BOOL)isRelayReachable:(NSDictionary *)relay
{
  NSString *base = [self baseAddressForRelay:relay];
  if (base.length == 0) {
    return NO;
  }
  NSURL *url = [NSURL URLWithString:[base stringByAppendingString:@"/health"]];
  if (url == nil) {
    return NO;
  }
  NSMutableURLRequest *request =
    [NSMutableURLRequest requestWithURL:url
                            cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                        timeoutInterval:XPRelayHealthTimeout];
  request.HTTPMethod = @"GET";

  __block BOOL reachable = NO;
  dispatch_semaphore_t semaphore = dispatch_semaphore_create(0);
  NSURLSessionDataTask *task =
    [[NSURLSession sharedSession] dataTaskWithRequest:request
                                    completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
      if (error == nil && [response isKindOfClass:[NSHTTPURLResponse class]] &&
          [(NSHTTPURLResponse *)response statusCode] == 200 && data.length > 0) {
        id object = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
        if ([object isKindOfClass:[NSDictionary class]] &&
            [((NSDictionary *)object)[@"app"] isEqualToString:@"xuperrelay"]) {
          reachable = YES;
        }
      }
      dispatch_semaphore_signal(semaphore);
    }];
  [task resume];
  dispatch_semaphore_wait(semaphore, dispatch_time(DISPATCH_TIME_NOW,
                                                   (int64_t)((XPRelayHealthTimeout + 0.5) * NSEC_PER_SEC)));
  return reachable;
}

+ (void)startSessionWithSource:(NSString *)source
                       headers:(NSDictionary *)headers
                         start:(double)start
                         audio:(NSString *)audio
                         relay:(NSDictionary *)relay
                    completion:(void (^)(NSDictionary *, NSError *))completion
{
  void (^finish)(NSDictionary *, NSError *) = ^(NSDictionary *session, NSError *error) {
    dispatch_async(dispatch_get_main_queue(), ^{
      if (completion != nil) {
        completion(session, error);
      }
    });
  };

  if (source.length == 0) {
    finish(nil, [NSError errorWithDomain:@"XPRelayClient"
                                    code:2
                                userInfo:@{ NSLocalizedDescriptionKey : @"El contenido no tiene direccion" }]);
    return;
  }
  NSString *base = [self baseAddressForRelay:relay];
  NSURL *url = base.length > 0 ? [NSURL URLWithString:[base stringByAppendingString:@"/session"]] : nil;
  if (url == nil) {
    finish(nil, [NSError errorWithDomain:@"XPRelayClient"
                                    code:3
                                userInfo:@{ NSLocalizedDescriptionKey : @"El relay no tiene una direccion valida" }]);
    return;
  }

  NSMutableDictionary *payload = [NSMutableDictionary dictionary];
  payload[@"src"] = source;
  if (start > 1.0) {
    payload[@"start"] = @(floor(start));
  }
  NSString *language = [audio isKindOfClass:[NSString class]] ? audio.lowercaseString : @"";
  if ([language rangeOfString:@"^[a-z]{2,3}$"
                      options:NSRegularExpressionSearch].location != NSNotFound) {
    payload[@"audio"] = language;
  }
  if ([headers isKindOfClass:[NSDictionary class]] && headers.count > 0) {
    NSMutableDictionary *clean = [NSMutableDictionary dictionary];
    [headers enumerateKeysAndObjectsUsingBlock:^(id key, id value, BOOL *stop) {
      if ([key isKindOfClass:[NSString class]] && [value isKindOfClass:[NSString class]]) {
        clean[key] = value;
      }
    }];
    if (clean.count > 0) {
      payload[@"headers"] = clean;
    }
  }

  NSError *encodingError = nil;
  NSData *body = [NSJSONSerialization dataWithJSONObject:payload options:0 error:&encodingError];
  if (body == nil) {
    finish(nil, encodingError);
    return;
  }

  NSMutableURLRequest *request =
    [NSMutableURLRequest requestWithURL:url
                            cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                        timeoutInterval:XPRelaySessionTimeout];
  request.HTTPMethod = @"POST";
  request.HTTPBody = body;
  [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];

  NSURLSessionDataTask *task =
    [[NSURLSession sharedSession] dataTaskWithRequest:request
                                    completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
      if (error != nil) {
        finish(nil, error);
        return;
      }
      NSInteger status = [response isKindOfClass:[NSHTTPURLResponse class]]
        ? [(NSHTTPURLResponse *)response statusCode]
        : 0;
      id object = data.length > 0 ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
      if ([object isKindOfClass:[NSDictionary class]] &&
          [((NSDictionary *)object)[@"playlist"] isKindOfClass:[NSString class]]) {
        finish((NSDictionary *)object, nil);
        return;
      }
      NSString *message = [object isKindOfClass:[NSDictionary class]]
        ? ((NSDictionary *)object)[@"error"]
        : nil;
      if (![message isKindOfClass:[NSString class]] || message.length == 0) {
        message = [NSString stringWithFormat:@"El relay respondio con un error (%ld)", (long)status];
      }
      finish(nil, [NSError errorWithDomain:@"XPRelayClient"
                                      code:4
                                  userInfo:@{ NSLocalizedDescriptionKey : message }]);
    }];
  [task resume];
}

+ (void)keepAliveSession:(NSString *)identifier relay:(NSDictionary *)relay
{
  [self sendRequestWithMethod:@"POST" suffix:@"keepalive" identifier:identifier relay:relay];
}

+ (void)cancelSession:(NSString *)identifier relay:(NSDictionary *)relay
{
  [self sendRequestWithMethod:@"DELETE" suffix:nil identifier:identifier relay:relay];
}

+ (void)sendRequestWithMethod:(NSString *)method
                       suffix:(NSString *)suffix
                   identifier:(NSString *)identifier
                        relay:(NSDictionary *)relay
{
  if (identifier.length == 0) {
    return;
  }
  NSString *base = [self baseAddressForRelay:relay];
  if (base.length == 0) {
    return;
  }
  NSString *path = [NSString stringWithFormat:@"/s/%@", identifier];
  if (suffix.length > 0) {
    path = [path stringByAppendingFormat:@"/%@", suffix];
  }
  NSURL *url = [NSURL URLWithString:[base stringByAppendingString:path]];
  if (url == nil) {
    return;
  }
  NSMutableURLRequest *request =
    [NSMutableURLRequest requestWithURL:url
                            cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                        timeoutInterval:8.0];
  request.HTTPMethod = method;
  NSURLSessionDataTask *task =
    [[NSURLSession sharedSession] dataTaskWithRequest:request
                                    completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
      (void)data;
      (void)response;
      (void)error;
    }];
  [task resume];
}

@end
