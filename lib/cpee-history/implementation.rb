#!/usr/bin/ruby
#
# This file is part of CPEE-HISTORY.
#
# CPEE-HISTORY is free software: you can redistribute it and/or
# modify it under the terms of the GNU General Public License as published
# by the Free Software Foundation, either version 3 of the License, or (at
# your option) any later version.
#
# CPEE-HISTORY is distributed in the hope that it will be useful, but
# WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the GNU General
# Public License for more details.
#
# You should have received a copy of the GNU General Public License along
# with CPEE-HISTORY (file LICENSE in the main directory). If not, see
# <http://www.gnu.org/licenses/>.

require 'riddl/server'
require 'json'
require 'date'
require 'fileutils'
require 'open3'
require 'xml/smart'

module CPEE
  module History
    SERVER = File.expand_path(File.join(__dir__,'implementation.xml'))
    GIT_LOCK = Mutex.new
    CONNECTIONS = {}
    CONNECTIONS_LOCK = Mutex.new

    def self::notify(uuid) #{{{
      CONNECTIONS_LOCK.synchronize do
        CONNECTIONS.fetch(uuid,[]).each { |c| c.send('commit') }
      end
    end #}}}
    def self::heartbeat #{{{
      CONNECTIONS_LOCK.synchronize do
        CONNECTIONS.each_value { |cs| cs.each { |c| c.send_with_id('','heartbeat') } }
      end
    end #}}}

    def self::git_init(history) #{{{
      # history has to be a repository of its own, one around it (e.g. the code
      # of this service) does not count
      root = File.realpath(history)
      top, status = Open3.capture2e('git', 'rev-parse', '--show-toplevel', chdir: root)
      return if status.success? && top.strip == root
      Open3.capture2e('git', 'init', '-q', chdir: root)
      Open3.capture2e('git', 'add', '-A', chdir: root)
      Open3.capture2e('git', '-c', 'user.name=E. L. Brown', '-c', 'user.email=dev@null.com', 'commit', '-q', '--allow-empty', '-m', 'initial', chdir: root)
      puts "➡ History directory #{root} is now a git repository"
    end #}}}

    module Util #{{{
      def git_commit(history,new,author,message)
        # commits in the background, no shell
        root = File.realpath(history)
        Thread.new do
          GIT_LOCK.synchronize do
            Open3.capture2e('git','add','-A','--',new,chdir: root)
            _, status = Open3.capture2e('git','-c','user.name=' + author,'-c','user.email=dev@null.com','commit','-q','-m',message,'--',new,chdir: root)
            CPEE::History::notify(new.split('/').first) if status.success?
          end
        rescue => e
          warn 'git commit of ' + new + ' failed: ' + e.message
        end
      end

      def get_commits(history,path)
        out, status = Open3.capture2('git','log','--format=%H%x09%aI%x09%s','--',path,chdir: File.realpath(history))
        return [] unless status.success?
        out.split("\n").map do |line|
          uuid, time, message = line.split("\t",3)
          { :uuid => uuid, :time => DateTime.parse(time), :message => message.to_s }
        end
      end

      def get_file_in_commit(history,path,commit)
        # empty string if the file does not exist in that commit
        return '' unless commit =~ /\A[0-9a-f]{4,64}\z/
        out, _, status = Open3.capture3('git','show',commit + ':' + path,chdir: File.realpath(history))
        status.success? ? out : ''
      end


      def hash_to_xml(hash,root_name)
        doc = XML::Smart.string("<#{root_name}></#{root_name}>")
        hash.each() { |k,v|
          begin
            doc.root().append(XML::Smart.string("<#{k}>#{v}</#{k}>").root())
          rescue
            doc.root().add(k.to_s,v.to_s)
          end
        }
        return doc
      end

      def changes_message(filename,doc,what)
        old = if File.exist?(filename) && !File.zero?(filename)
          XML::Smart.string(File.read(filename)).root().find('*').map { |e| [e.qname.name, e.dump] }.to_h
        else
          {}
        end
        new = doc.root().find('*').map { |e| [e.qname.name, e.dump] }.to_h
        parts = []
        changed = new.keys.select { |k| old.key?(k) && old[k] != new[k] }
        added = new.keys - old.keys
        removed = old.keys - new.keys
        parts << 'changed: ' + changed.join(', ') if changed.any?
        parts << 'added: ' + added.join(', ') if added.any?
        parts << 'removed: ' + removed.join(', ') if removed.any?
        parts.empty? ? nil : what + ' ' + parts.join('; ')
      end
    end #}}}

    class SaveFromCpeeStream < Riddl::Implementation #{{{
      include Util
      def response
        type = @p[0].value()
        topic = @p[1].value()
        event = @p[2].value()
        content = JSON.parse(@p[3].value().read())
        uuid = content['instance-uuid']
        if(Dir.exist?(File.join(@a[0][:history_dir],uuid)).!()) then
          FileUtils.mkdir(File.join(@a[0][:history_dir],uuid))
        end
        pp uuid
        pp type
        pp topic
        pp event
        pp content

        to_write = nil
        filename = nil
        message = nil
        if(type == 'event' && topic == 'description' && (event == 'change')) then
          dslx = content['content']['dslx'].to_s
          message = XML::Smart.string(dslx).root().attributes['change'] unless dslx.strip.empty?
          message = 'description changed' if message.nil? || message.strip.empty?
          to_write = XML::Smart.string(content['content']['description'])
          to_write.root().attributes.delete_at!('change')
          filename = File.join(@a[0][:history_dir],uuid,'description')
        elsif(type == 'event' && ['dataelements','endpoints','attributes'].include?(topic) && event == 'modify') then
          filename = File.join(@a[0][:history_dir],uuid,topic)
          to_write = hash_to_xml(content['content']['values'],topic)
          message = changes_message(filename,to_write,topic)
          to_write = nil if message.nil?
        end
        if(to_write.nil?().!() && filename.nil?().!()) then
          File.write(filename,to_write)
          history = filename.split('/')[0..-3].join('/')
          new = filename.split('/')[-2..-1].join('/')
          author = 'E. L. Brown'
          git_commit(history,new,author,message)
          return Riddl::Parameter::Complex.new("json","application/json",{:updated_file => filename}.to_json())
        else
          return Riddl::Parameter::Complex.new("json","application/json",{:error => 'no file or to_write'}.to_json())
        end
      end
    end #}}}

    class GetInstances < Riddl::Implementation #{{{
      include Util
      def response
        return Riddl::Parameter::Complex.new("json","application/json",{:instances => Dir.children(@a[0][:history_dir]).filter() { |el| el.start_with?('.').!() }.sort() { |a,b| a <=> b }}.to_json())
      end
    end #}}}

    class GetCommits < Riddl::Implementation #{{{
      include Util
      def response
        history = @a[0][:history_dir]
        commits = get_commits(history,@r[-2])
        return Riddl::Parameter::Complex.new("json","application/json",{:commits => commits}.to_json())
      end
    end #}}}

    class CommitsSSE < Riddl::SSEImplementation #{{{
      def onopen
        @uuid = @r[-2]
        CONNECTIONS_LOCK.synchronize do
          (CONNECTIONS[@uuid] ||= []) << self
        end
        true
      end

      def onclose
        CONNECTIONS_LOCK.synchronize do
          CONNECTIONS[@uuid]&.delete(self)
          CONNECTIONS.delete(@uuid) if CONNECTIONS[@uuid]&.empty?
        end
      end
    end #}}}

    class GetFile < Riddl::Implementation #{{{
      include Util
      def response
        history = @a[0][:history_dir]
        file = @r[-1]
        commit = @r[-2]
        instance = @r[-4]
        file_content = get_file_in_commit(history,File.join(instance,file),commit)
        ret = !file_content.strip.empty? ? XML::Smart.string(file_content) : XML::Smart.string("<#{file}></#{file}>")
        return Riddl::Parameter::Complex.new("xml","application/xml",ret.to_s())
      end
    end #}}}

    class GetTestsetFile < Riddl::Implementation #{{{
      include Util
      def response
        history = @a[0][:history_dir]
        commit = @r[-2]
        instance = @r[-4]
        description = get_file_in_commit(history,File.join(instance,'description'),commit)
        dataelements = get_file_in_commit(history,File.join(instance,'dataelements'),commit)
        endpoints = get_file_in_commit(history,File.join(instance,'endpoints'),commit)
        attributes = get_file_in_commit(history,File.join(instance,'attributes'),commit)
        description_xml = !description.strip.empty? ? XML::Smart.string(description) : XML::Smart.string('<description xmlns="http://cpee.org/ns/description/1.0"></description>')
        dataelements_xml = !dataelements.strip.empty? ? XML::Smart.string(dataelements) : XML::Smart.string('<dataelements></dataelements>')
        endpoints_xml = !endpoints.strip.empty? ? XML::Smart.string(endpoints) : XML::Smart.string('<endpoints></endpoints>')
        attributes_xml = !attributes.strip.empty? ? XML::Smart.string(attributes) : XML::Smart.string('<attributes></attributes>')
        testset = XML::Smart.string(File.read(File.join(__dir__,'testset_skeleton.xml')))
        testset.register_namespace(:properties,'http://cpee.org/ns/properties/2.0')
        testset.register_namespace(:description,'http://cpee.org/ns/description/1.0')
        testset.find('properties:testset/properties:dataelements').first().replace_by(dataelements_xml.root())
        testset.find('properties:testset/properties:endpoints').first().replace_by(endpoints_xml.root())
        testset.find('properties:testset/properties:attributes').first().replace_by(attributes_xml.root())
        testset.find('properties:testset/properties:description/description:description').first().replace_by(description_xml.root())
        return Riddl::Parameter::Complex.new("xml","application/xml",testset.to_s())
      end
    end #}}}


    def self::implementation(opts)
      opts[:base]        ||= Dir.pwd
      opts[:history_dir]   = File.expand_path(opts[:history_dir] || 'history', opts[:base])
      FileUtils.mkdir_p opts[:history_dir]

      Proc.new do
        startup do
          CPEE::History::git_init(opts[:history_dir])
        end

        parallel do
          loop do
            CPEE::History::heartbeat
            sleep 15
          end
        end

        on resource do
          run SaveFromCpeeStream, opts if post
          on resource 'instances' do
            run GetInstances, opts if get
            on resource '[a-zA-Z\d_-]+' do
              on resource 'commits' do
                run GetCommits, opts if get
                run CommitsSSE, opts if sse
                on resource '[a-zA-Z\d_-]+' do
                  on resource 'description' do
                    run GetFile, opts if get
                  end
                  on resource 'dataelements' do
                    run GetFile, opts if get
                  end
                  on resource 'endpoints' do
                    run GetFile, opts if get
                  end
                  on resource 'attributes' do
                    run GetFile, opts if get
                  end
                  on resource 'testset' do
                    run GetTestsetFile, opts if get
                  end
                end
              end
            end
          end
        end
      end
    end
  end
end
