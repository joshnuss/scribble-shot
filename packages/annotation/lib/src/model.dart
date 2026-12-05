import 'dart:math';

enum Brush { pen, marker, highlighter }

String newId() {
  final random = Random.secure();
  return List.generate(
    16,
    (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();
}

bool validId(String value) => RegExp(r'^[A-Za-z0-9_-]{1,64}$').hasMatch(value);

final class Sample {
  final double x, y, pressure;
  const Sample(this.x, this.y, this.pressure);

  factory Sample.fromJson(List<dynamic> value) {
    if (value.length != 3)
      throw const FormatException('Expected x, y, pressure');
    return Sample(
      (value[0] as num).toDouble(),
      (value[1] as num).toDouble(),
      (value[2] as num).toDouble(),
    );
  }

  List<double> toJson() => [x, y, pressure];
}

final class Stroke {
  final String id, color;
  final Brush tool;
  final double width;
  final int? seq;
  final List<Sample> points;

  Stroke({
    required this.id,
    required this.tool,
    required this.color,
    required this.width,
    required Iterable<Sample> points,
    this.seq,
  }) : points = List.unmodifiable(points) {
    if (!validId(id) ||
        !RegExp(r'^#[0-9a-fA-F]{8}$').hasMatch(color) ||
        !width.isFinite ||
        width < 0.5 ||
        width > 512 ||
        this.points.isEmpty ||
        this.points.length > 10000 ||
        this.points.any(
          (p) =>
              !p.x.isFinite ||
              !p.y.isFinite ||
              !p.pressure.isFinite ||
              p.pressure < 0 ||
              p.pressure > 1,
        )) {
      throw const FormatException('Invalid stroke');
    }
  }

  factory Stroke.fromJson(Map<String, dynamic> json) => Stroke(
    id: json['id'] as String,
    tool: Brush.values.byName(json['tool'] as String),
    color: json['color'] as String,
    width: (json['width'] as num).toDouble(),
    points: (json['points'] as List).map((p) => Sample.fromJson(p as List)),
    seq: json['seq'] as int?,
  );

  Map<String, dynamic> toJson() => {
    'id': id,
    if (seq != null) 'seq': seq,
    'tool': tool.name,
    'color': color,
    'width': width,
    'points': points.map((p) => p.toJson()).toList(),
  };
}

final class AnnotationReturn {
  final String requestId, status;
  final int? revision;
  final bool destinationBound;

  const AnnotationReturn({
    required this.requestId,
    required this.status,
    this.revision,
    this.destinationBound = false,
  });

  factory AnnotationReturn.fromJson(Map<String, dynamic> json) =>
      AnnotationReturn(
        requestId: json['requestId'] as String,
        status: json['status'] as String,
        revision: json['revision'] as int?,
        destinationBound: json['destinationBound'] as bool? ?? false,
      );

  Map<String, dynamic> toJson() => {
    'requestId': requestId,
    'status': status,
    'destinationBound': destinationBound,
    if (revision != null) 'revision': revision,
  };
}

final class Document {
  final String id, title, imageSha256, createdAt, updatedAt;
  final int width, height, revision;
  final List<Stroke> strokes;
  final bool canUndo, canRedo;
  final AnnotationReturn? annotationReturn;

  Document({
    required this.id,
    required this.title,
    required this.imageSha256,
    required this.createdAt,
    required this.updatedAt,
    required this.width,
    required this.height,
    required this.revision,
    required Iterable<Stroke> strokes,
    required this.canUndo,
    required this.canRedo,
    this.annotationReturn,
  }) : strokes = List.unmodifiable(
         strokes.toList()..sort((a, b) => a.seq!.compareTo(b.seq!)),
       ) {
    if (!validId(id) ||
        !RegExp(r'^[a-f0-9]{64}$').hasMatch(imageSha256) ||
        width <= 0 ||
        height <= 0 ||
        revision < 0 ||
        this.strokes.any((s) => s.seq == null)) {
      throw const FormatException('Invalid document snapshot');
    }
  }

  factory Document.fromJson(Map<String, dynamic> json) => Document(
    id: json['id'] as String,
    title: json['title'] as String,
    imageSha256: json['imageSha256'] as String,
    createdAt: json['createdAt'] as String,
    updatedAt: json['updatedAt'] as String,
    width: json['width'] as int,
    height: json['height'] as int,
    revision: json['revision'] as int,
    strokes: (json['strokes'] as List).map(
      (s) => Stroke.fromJson(s as Map<String, dynamic>),
    ),
    canUndo: json['canUndo'] as bool,
    canRedo: json['canRedo'] as bool,
    annotationReturn: json['annotationReturn'] == null
        ? null
        : AnnotationReturn.fromJson(
            json['annotationReturn'] as Map<String, dynamic>,
          ),
  );

  Document apply(Map<String, dynamic> delta) {
    final next = {for (final s in strokes) s.id: s};
    for (final id in delta['remove'] as List) {
      next.remove(id);
    }
    for (final json in delta['add'] as List) {
      final stroke = Stroke.fromJson(json as Map<String, dynamic>);
      next[stroke.id] = stroke;
    }
    return Document(
      id: id,
      title: title,
      imageSha256: imageSha256,
      createdAt: createdAt,
      updatedAt: updatedAt,
      width: width,
      height: height,
      revision: delta['revision'] as int,
      strokes: next.values,
      canUndo: delta['canUndo'] as bool,
      canRedo: delta['canRedo'] as bool,
      annotationReturn: annotationReturn,
    );
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'title': title,
    'imageSha256': imageSha256,
    'createdAt': createdAt,
    'updatedAt': updatedAt,
    'width': width,
    'height': height,
    'revision': revision,
    'strokes': strokes.map((s) => s.toJson()).toList(),
    'canUndo': canUndo,
    'canRedo': canRedo,
    if (annotationReturn != null)
      'annotationReturn': annotationReturn!.toJson(),
  };
}
