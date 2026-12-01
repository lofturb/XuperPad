//
//  XPRelayClient.h
//  Cliente del reproductor 2 (relay H.264 en la red local).
//

#import <Foundation/Foundation.h>

/// Cliente del relay: descubre el equipo, crea sesiones y las libera.
@interface XPRelayClient : NSObject

/// Busca un relay en la red local; usa el ultimo recordado si no responde el sondeo.
+ (void)discoverWithCompletion:(void (^)(NSDictionary *relay, NSError *error))completion;

/// Pide al relay una sesion H.264 para una direccion y cabeceras del portal.
+ (void)startSessionWithSource:(NSString *)source
                       headers:(NSDictionary *)headers
                         start:(double)start
                         audio:(NSString *)audio
                         relay:(NSDictionary *)relay
                    completion:(void (^)(NSDictionary *session, NSError *error))completion;

/// Mantiene viva una sesion mientras el reproductor esta en pausa.
+ (void)keepAliveSession:(NSString *)identifier relay:(NSDictionary *)relay;

/// Libera una sesion y detiene su transcodificacion.
+ (void)cancelSession:(NSString *)identifier relay:(NSDictionary *)relay;

/// Ultimo relay que respondio, o nil si nunca hubo uno.
+ (NSDictionary *)cachedRelay;

/// Guarda un relay para los proximos intentos.
+ (void)rememberRelay:(NSDictionary *)relay;

@end
