import 'dart:typed_data';

class MAVLinkParser {

  static Map<String,dynamic>? parse(Uint8List data){

    if(data.length < 6){
      return null;
    }

    final msgId = data[5];

    switch(msgId){

      case 0:
        return {
          "type":"heartbeat"
        };

      case 24:
        return {
          "type":"gps"
        };

      case 33:
        return {
          "type":"position"
        };

      case 77:
        return {
          "type":"ack"
        };

      default:
        return {
          "type":"unknown"
        };
    }
  }
}