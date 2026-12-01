# Run with `bundle exec rails runner` in a Zammad container with the initializer.
# All fixtures roll back. SMTP is replaced locally; no delayed jobs are run.
raise 'gate not loaded' unless Transaction::Notification < SecureStepsNotificationGate::Notification

module GateMailProbe
  def deliver(*)
    raise 'unexpected direct delivery'
  end
end
Channel.prepend(GateMailProbe)
deliveries = []
NotificationFactory::Mailer.define_singleton_method(:deliver) { |data| deliveries << data[:recipient].id; true }
SecureStepsNotificationGate::ReleaseJob.define_singleton_method(:perform_later) { |id| id }

ActiveRecord::Base.transaction do
  setting = Setting.find_or_initialize_by(name: SecureStepsNotificationGate::SETTING)
  setting.assign_attributes(title: 'Gate verification', description: 'Rollback-only test', options: {},
                            preferences: {}, area: 'SecureSteps', state: 1, frontend: false)
  setting.save!
  UserInfo.current_user_id = 1
  [
    ['spam', 1, false, false], ['clear', 1, true, true], ['vendor', 1, true, false],
    ['review', 1, true, false], ['clear', 4, true, false],
  ].each do |verdict, group, notify, reply|
    ticket = Ticket.create!(title: 'Filtertest', group_id: group, customer_id: 729)
    article = Ticket::Article.create!(ticket: ticket, type_id: 1, sender_id: 2, internal: false,
                                      from: 'filterprobe@example.org', subject: 'Filtertest',
                                      body: 'Test', content_type: 'text/plain', created_by_id: 729)
    ticket.reload
    raise 'original article missing' unless SecureStepsNotificationGate.original(ticket)&.id == article.id
    event = {object: 'Ticket', object_id: ticket.id, type: 'create', article_id: article.id, user_id: 729, created_at: article.created_at}
    deliveries.clear
    record = -> { SecureStepsNotificationGate.record(article, 'verdict', verdict) }
    record.call if verdict == 'vendor'
    Transaction::Notification.new(event, interface_handle: 'postmaster').perform
    Transaction::Notification.new(event.merge(type: 'update'), {}).perform
    raise 'premature delivery' if deliveries.any? || ticket.articles.where(sender_id: 3).exists?
    record.call
    2.times { SecureStepsNotificationGate::ReleaseJob.new.perform(article.id) }
    raise 'agent recipients incorrect' unless deliveries.any? == notify && deliveries == deliveries.uniq
    mails = ticket.articles.where(sender_id: 3, type_id: 1)
    raise 'wrong acknowledgement' unless mails.count == (reply ? 1 : 0)
    raise 'wrong recipient' if reply && mails.first.to != 'filterprobe@example.org'
    raise 'missing completion marker' unless article.reload.preferences.dig(SecureStepsNotificationGate::KEY, 'released_at')
    puts "#{verdict} group #{group}: #{deliveries.size} simulated agent emails, #{mails.count} acknowledgement articles"
    TransactionDispatcher.reset
  end
  ticket = Ticket.last
  base = {ticket_id: ticket.id, ticket_number: ticket.number, ok: true, dry_run: false, action: 'pass_through', reason: 'legitimate'}
  [{dry_run: true}, {ticket_number: 'wrong'}, {reason: 'api_fehler_decision'}, {ok: false}].each do |overrides|
    raise 'invalid response approved' if SecureStepsNotificationGate.verdict(base.merge(overrides).to_json, ticket)
  end
  raise ActiveRecord::Rollback
end
