import 'dart:convert';
import 'dart:developer' as dev;

import 'package:get/get.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../commons/models/localized_text.dart';
import '../../commons/models/order_model.dart';
import '../../commons/models/review_model.dart';
import '../backend/backend.dart';
import '../backend/backend_client.dart';
import '../enums/enums.dart';
import '../network/api_call.dart';
import 'availability_service.dart';
import 'washup_db_service.dart';
import 'supabase_service.dart';

class SlotTakenException implements Exception {}
class SlotTooSoonException implements Exception {}
class SlotOutsideHoursException implements Exception {}

/// Past the branch's booking window (max_advance_days).
class SlotTooFarException extends SlotTakenException {}

/// A booking RPC refused the request. [code] is the server's reason,
/// e.g. `branch_unavailable`, `order_not_cancellable` (see migration 20261019120000).
class BookingException implements Exception {
  final String code;

  const BookingException(this.code);

  @override
  String toString() => 'BookingException($code)';
}

class OrderService {
  WashUpDbService get _db => Get.find<WashUpDbService>();

  static const _toasts = {
    OrderStatus.confirmed: LocalizedText('تم تأكيد حجزك', 'Your booking is confirmed'),
    OrderStatus.waiting: LocalizedText('تم تسجيل وصولك', 'You have checked in'),
    OrderStatus.inService: LocalizedText('بدأ تنفيذ الخدمة', 'Service started'),
    OrderStatus.completed: LocalizedText('اكتملت الخدمة', 'Service completed'),
    OrderStatus.cancelled: LocalizedText('تم إلغاء الحجز', 'Booking cancelled'),
  };

  /// Orders are written only by server RPCs, which price, number and validate
  /// the booking. Slot errors become [SlotTakenException], the rest [BookingException];
  /// a lost connection or timeout is an [ApiException] (never retried: the
  /// booking may already exist).
  ///
  /// [backend] is the same request on the new backend, which refuses with the same names.
  Future<Map<String, dynamic>> _rpc(
    String fn,
    Map<String, dynamic> params, {
    required Future<dynamic> Function() backend,
  }) async {
    try {
      final res = await ApiCall.write<dynamic>(
        () => Backend.on ? backend() : SupabaseService.client.rpc(fn, params: params),
        tag: fn,
      );
      return Map<String, dynamic>.from(res as Map);
    } on PostgrestException catch (e) {
      dev.log('[OrderService] $fn refused: ${e.code} ${e.message}');
      if (e.message == 'slot_too_soon') throw SlotTooSoonException();
      if (e.message == 'slot_outside_hours') throw SlotOutsideHoursException();
      if (e.message == 'slot_too_far') throw SlotTooFarException();
      if (e.message.startsWith('slot_')) throw SlotTakenException();
      throw BookingException(e.message);
    }
  }

  /// Copies the server's view of an order onto the instance the UI holds.
  void _applyServerState(OrderModel order, Map<String, dynamic> json) {
    final fresh = OrderModel.fromJson(json);
    order
      ..status = fresh.status
      ..paymentStatus = fresh.paymentStatus
      ..scheduledAt = fresh.scheduledAt
      ..cancelReason = fresh.cancelReason
      ..cancelledBy = fresh.cancelledBy
      ..timeline.clear()
      ..timeline.addAll(fresh.timeline);
    _db.orders.refresh();
  }

  /// The booking last sent to the backend and its key. Sending the same booking again after a lost answer uses the same
  /// key, so the server returns the booking it already made instead of making a second one.
  static ({String booking, String key})? _attempt;

  static Future<dynamic> _book(Map<String, dynamic> booking) {
    final text = jsonEncode(booking);
    if (_attempt?.booking != text) _attempt = (booking: text, key: newKey());
    return Backend.api.post('/customer/orders', body: booking, key: _attempt!.key);
  }

  Future<OrderModel> create({
    required String branchId,
    required String primaryId,
    required List<String> addonIds,
    required String vehicleId,
    required DateTime slot,
  }) async {
    final json = await _rpc('create_order', {
      'p_branch_id': branchId,
      'p_vehicle_id': vehicleId,
      'p_primary_service_id': primaryId,
      'p_scheduled_at': AvailabilityService.toUtcIsoString(slot),
      'p_addon_service_ids': addonIds,
    }, backend: () => _book({
      'branch_id': branchId,
      'service_id': primaryId,
      'addon_ids': addonIds,
      'vehicle_id': vehicleId,
      'scheduled_at': AvailabilityService.toUtcIsoString(slot),
    }));
    _attempt = null;
    final order = OrderModel.fromJson(json);
    _db.upsertOrders([order]);
    // The "created" notification comes from the orders trigger on the server.
    return order;
  }

  /// Sends the customer's booking note to the wash (order_notes through the
  /// add_customer_order_note RPC, GAP-035). Returns whether it was saved; a
  /// database without that RPC yet counts as not saved. Never throws: the
  /// booking itself already exists.
  Future<bool> addNote(String orderId, String note) async {
    final text = note.trim();
    if (text.isEmpty) return true;
    try {
      await ApiCall.write<dynamic>(
        () => Backend.on
            ? Backend.api.post('/customer/orders/$orderId/notes', body: {'text': text})
            : SupabaseService.client.rpc('add_customer_order_note', params: {'p_order_id': orderId, 'p_note': text}),
        tag: 'add_customer_order_note',
      );
      return true;
    } catch (e) {
      dev.log('[OrderService] booking note not saved: $e');
      return false;
    }
  }

  bool insideFreeWindow(OrderModel order) {
    final branch = _db.branch(order.branchId);
    final mins = order.scheduledAt.difference(DateTime.now()).inMinutes;
    return mins < (branch?.settings.freeCancelMin ?? 60);
  }

  Future<void> cancel(OrderModel order, String reason) async {
    final json = await _rpc(
      'cancel_order',
      {'p_order_id': order.id, 'p_reason': reason},
      backend: () => Backend.api.post('/customer/orders/${order.id}/cancel', body: {'reason': reason}),
    );
    _applyServerState(order, json);
    // The same booking may be made again from here on.
    _attempt = null;
    order.lateCancel = json['late_cancel'] == true;
    // The "cancelled" notification comes from the orders trigger on the server.
  }

  Future<void> reschedule(OrderModel order, DateTime slot) async {
    final json = await _rpc('reschedule_order', {
      'p_order_id': order.id,
      'p_scheduled_at': AvailabilityService.toUtcIsoString(slot),
    }, backend: () => Backend.api.post('/customer/orders/${order.id}/reschedule', body: {
      'scheduled_at': AvailabilityService.toUtcIsoString(slot),
    }));
    _applyServerState(order, json);
    order.timeline.add(TimelineEntry('rescheduled', DateTime.now()));
  }

  /// Throws when the server did not save it.
  Future<void> review(OrderModel order, int stars, List<String> tags, String comment) async {
    final customer = _db.customerById(order.customerId);
    final branch = _db.branch(order.branchId);
    ReviewModel build(String id) => ReviewModel(
      id: id,
      orderId: order.id,
      customerName: customer?.name ?? '',
      branchId: order.branchId,
      // The server takes the wash from the order (guard_customer_review); no seed id (GAP-040).
      businessId: branch?.businessId ?? '',
      customerId: order.customerId,
      serviceId: order.primary.serviceId,
      serviceName: order.primary.name,
      stars: stars,
      comment: comment,
      tags: tags,
      createdAt: DateTime.now(),
    );
    final id = await _db.saveReview(build('rv_${DateTime.now().microsecondsSinceEpoch}'));
    _db.reviews.insert(0, build(id));
  }

  Future<String> report(OrderModel order, String category, String description) async {
    await Future.delayed(const Duration(milliseconds: 50));
    final branch = _db.branch(order.branchId);
    final row = {
      'id': 'cp_${DateTime.now().microsecondsSinceEpoch}',
      'order_id': order.id,
      'customer_id': order.customerId,
      'branch_id': order.branchId,
      // Set from the order by guard_customer_complaint; no seed id (GAP-040).
      'business_id': branch?.businessId ?? '',
      'category': category,
      'description': description,
      'status': 'open',
      'created_at': DateTime.now().toUtc().toIso8601String(),
    };
    // The database numbers the ticket; the one shown is the one support sees.
    final ticket = await _db.insertComplaint(row);
    _db.complaints.add({...row, 'ticket': ticket});
    order.complaintId = ticket;
    _db.orders.refresh();
    return ticket;
  }

  /// Debug-only simulation of the car wash moving an order along. It changes
  /// the local copy only: on the server, only staff can change an order's status.
  void advance(OrderModel order) {
    final next = switch (order.status) {
      OrderStatus.pending => OrderStatus.confirmed,
      OrderStatus.confirmed => OrderStatus.waiting,
      OrderStatus.waiting => OrderStatus.inService,
      OrderStatus.inService => OrderStatus.completed,
      _ => null,
    };
    if (next == null) {
      if (order.status == OrderStatus.completed && order.paymentStatus == PaymentStatus.pending) {
        order.paymentStatus = PaymentStatus.paid;
        _db.orders.refresh();
      }
      return;
    }
    order
      ..status = next
      ..timeline.add(TimelineEntry(next.key, DateTime.now()));
    _db.orders.refresh();
    final title = _toasts[next];
    if (title != null) {
      _db.notify(
        userId: order.customerId,
        type: next.key,
        title: title,
        body: LocalizedText(order.number, order.number),
        orderId: order.id,
      );
    }
  }
}
