# frozen_string_literal: true

require 'rails_helper'

RSpec.describe ActiveRecord::AsyncConnectionPool::PoolExtension do
  include_context 'with a raw pool database'

  it 'discards inherited raw connections in the child without closing them', :aggregate_failures do
    conn = pool.lease_connection
    conn.execute('SELECT 1')
    raw = conn.pin { raw_of(conn) }

    reader, writer = IO.pipe
    pid = Process.fork do
      reader.close
      pool.discard!
      writer.write(pool.raw_pool.stat[:connections].to_s)
      writer.close
      Process.exit!(0)
    end
    writer.close
    Process.wait(pid)

    expect(reader.read).to eq('0')
    expect(raw).not_to be_closed
    expect(conn.pin { raw_of(conn) }).to equal(raw)
    expect(conn.select_value('SELECT 1')).to eq(1)
    expect(pool.raw_pool.stat[:connections]).to eq(1)
  ensure
    reader&.close
  end
end
