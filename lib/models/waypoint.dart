class Waypoint {
  final double lat;
  final double lon;
  final double alt;

  Waypoint({
    required this.lat,
    required this.lon,
    required this.alt,
  });

  Map<String, dynamic> toJson() {
    return {
      "lat": lat,
      "lon": lon,
      "alt": alt,
    };
  }

  factory Waypoint.fromJson(Map<String, dynamic> json) {
    return Waypoint(
      lat: json["lat"],
      lon: json["lon"],
      alt: json["alt"],
    );
  }
}